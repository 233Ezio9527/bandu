import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

void main() {
  late ReaderStore store;
  late ShelfRepository shelf;
  late int pdf;
  late List<PdfCanonicalPage> pages;
  const strict = CompanionSettings(profileId: 'offline');
  const path = '/synthetic/scope.pdf';
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    shelf = ShelfRepository(store, Directory('/synthetic'));
    pdf = await store.addBook('PDF', path, kind: 'pdf');
    await store.preparePdfIndex(pdf, path, 4);
    pages = [];
    var start = 0;
    for (final text in ['第一页旧事', '', '第三页新事', '第四页结局']) {
      final page = PdfCanonicalPage(
        ordinal: pages.length,
        start: start,
        text: text,
        width: 595,
        height: 842,
        rotation: 0,
      );
      pages.add(page);
      await store.appendPdfPage(pdf, path, page);
      start = page.page.unitEnd;
    }
  });
  tearDown(() => store.close());

  test('closed PDF uses its page bookmark and actual read evidence, never a stale text offset', () async {
    final early = await store.selection(pdf, 0, 6);
    final later = await store.selection(
      pdf,
      pages[2].page.start,
      pages[2].page.end,
    );
    await shelf.savePdfAnchor(pdf, const PdfPosition(2, fraction: 1));
    await expectLater(
      checkDetachedIdeaSource(store, early, strict),
      throwsStateError,
    );
    await store.markRead(pdf, [SourceRange(0, pages.last.page.unitEnd)]);
    await checkDetachedIdeaSource(store, early, strict);
    await expectLater(
      checkDetachedIdeaSource(store, later, strict),
      throwsStateError,
    );
    await shelf.savePdfPosition(pdf, 3);
    await checkDetachedIdeaSource(store, later, strict);
    await store.saveReadingState(
      pdf,
      ReadingState(offset: pages.last.page.unitEnd),
    );
    await shelf.savePdfPosition(pdf, 0);
    await expectLater(
      checkDetachedIdeaSource(store, early, strict),
      throwsStateError,
    );
    await checkDetachedIdeaSource(
      store,
      later,
      const CompanionSettings(profileId: 'offline', historicalRead: true),
    );
  });

  test(
    'blank saved pages keep canonical boundaries and cannot grant unread holes',
    () async {
      await shelf.savePdfPosition(pdf, 1);
      final early = await store.selection(pdf, 0, 6);
      await store.markRead(pdf, [
        const SourceRange(0, 2),
        const SourceRange(4, 6),
      ]);
      await expectLater(
        checkDetachedIdeaSource(store, early, strict),
        throwsStateError,
      );
      await store.markRead(pdf, [const SourceRange(2, 4)]);
      await checkDetachedIdeaSource(store, early, strict);
      await expectLater(
        checkDetachedIdeaSource(
          store,
          await store.selection(pdf, pages[2].page.start, pages[2].page.end),
          strict,
        ),
        throwsStateError,
      );
    },
  );

  test('legacy PDF page settings work but missing and invalid saved anchors fail closed', () async {
    final early = await store.selection(pdf, 0, 6);
    await store.markRead(pdf, [const SourceRange(0, 6)]);
    await expectLater(
      checkDetachedIdeaSource(store, early, strict),
      throwsStateError,
    );
    await store.customStatement(
      'INSERT INTO reading_options(book_id,config) VALUES(?,?)',
      [pdf, '{"pdfPage":2}'],
    );
    await checkDetachedIdeaSource(store, early, strict);
    await store.customStatement(
      'UPDATE reading_options SET config=? WHERE book_id=?',
      ['{"pdfAnchor":{"page":99}}', pdf],
    );
    await expectLater(
      checkDetachedIdeaSource(store, early, strict),
      throwsStateError,
    );
  });

  test('unindexed PDF bookmark never invents text coordinates', () async {
    final partial = await store.addBook(
      '未索引完',
      '/synthetic/partial.pdf',
      kind: 'pdf',
    );
    await store.preparePdfIndex(partial, '/synthetic/partial.pdf', 10);
    await store.appendPdfPage(partial, '/synthetic/partial.pdf', pages.first);
    await shelf.savePdfPosition(partial, 9);
    await store.markRead(partial, [const SourceRange(0, 6)]);
    final source = await store.selection(partial, 0, 6);
    await expectLater(
      checkDetachedIdeaSource(store, source, strict),
      throwsStateError,
    );
    await checkDetachedIdeaSource(
      store,
      source,
      const CompanionSettings(profileId: 'offline', historicalRead: true),
    );
  });

  test('cross-book summary can include closed PDF evidence and blocks it again after rewind', () async {
    final text = await store.addBook('小说', '/synthetic/text.txt');
    await store.addBlocks(text, [const TextBlock(0, 0, '小说的个人线索')]);
    await store.markRead(text, [const SourceRange(0, 7)]);
    await store.saveReadingState(text, const ReadingState(offset: 7));
    await store.markRead(pdf, [const SourceRange(0, 6)]);
    await shelf.savePdfPosition(pdf, 2);
    final ai = AiRepository(store), notes = IdeaRepository(store);
    await ai.saveProfile(
      const ApiProfile(
        id: 'offline',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
        isDefault: true,
      ),
    );
    for (final book in [text, pdf]) {
      await ai.saveSettings(book, strict);
    }
    final a = await notes.add(text, '小说点子', []);
    final b = await notes.add(
      pdf,
      'PDF 点子',
      [],
      attachments: [
        IdeaAttachment.original(
          await store.selection(pdf, 0, 6),
          filterVersion: (await store.filterPolicy(pdf)).version,
        ),
      ],
    );
    final sent = <List<Map<String, String>>>[];
    final session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values['offline'] = 'synthetic-only',
      checkSource: (_, _) async => throw StateError('来源书已关闭'),
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest(sent.add),
    );
    try {
      await session.summarizeAcrossBooks(text, [a.id, b.id]);
      expect(session.current!.status, 'complete');
      expect(sent, hasLength(1));
      await shelf.savePdfPosition(pdf, 0);
      await expectLater(
        session.summarizeAcrossBooks(text, [a.id, b.id]),
        throwsStateError,
      );
      expect(sent, hasLength(1));
      expect((await store.usageTotals()).attempts, 1);
    } finally {
      session.dispose();
    }
  });
}
