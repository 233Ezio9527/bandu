import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/filter_preview.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:bandu_reader/data/text_search.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

void main() {
  late ReaderStore store;
  late int id;
  late List<PdfCanonicalPage> pages;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    id = await store.addBook('PDF 独立坐标', 'source.pdf', kind: 'pdf');
    await store.preparePdfIndex(id, 'source.pdf', 4);
    pages = [];
    var start = 0;
    for (final body in ['银狐广告链接过桥。', '未读秘密：银狐变成了龙。', '', '最后💡的对白。']) {
      final page = PdfCanonicalPage(
        ordinal: pages.length,
        start: start,
        text: body,
        width: 600,
        height: 800,
        rotation: 0,
      );
      pages.add(page);
      await store.appendPdfPage(id, 'source.pdf', page);
      start = page.page.unitEnd;
    }
  });
  tearDown(() => store.close());
  test('PDF filters preserve canonical text and suppress AI/search text without granting unread permission', () async {
    await store.saveTextFilters(id, [const TextFilterRule('广告链接')]);
    final first = pages.first.page;
    final source = await store.selection(id, first.start, first.end);
    expect(source.text, '银狐广告链接过桥。');
    expect(source.displayText, '银狐过桥。');
    final access = TextSearchAccess(
      bookId: id,
      position: 0,
      visible: [SourceRange(0, first.unitEnd)],
    );
    final found = await store.searchText(access, '银狐');
    expect(found.hits.length, 1);
    expect(found.hits.single.excerpt.displayText, isNot(contains('广告')));
    expect((await store.searchText(access, '秘密')).hits, isEmpty);
    expect((await store.searchText(access, '广告')).hits, isEmpty);
    final preview = await FilterPreviewJob().run(
      store,
      id,
      [const TextFilterRule('广告链接')],
      permitted: (source) async => coversRange([
        SourceRange(0, first.unitEnd),
      ], SourceRange(source.start, source.end)),
    );
    expect(preview.counts, [1]);
    expect((await store.pdfPage(id, 0))!.hash, first.hash);
    expect((await store.readStatistics(id)).units, 0);
  });
  test('PDF AI uses only projected canonical selection, retains old explanation, and blocks unread source before dispatch', () async {
    final repo = AiRepository(store), vault = MemoryVault();
    const profile = ApiProfile(
      id: 'mock',
      name: '离线测试',
      baseUrl: 'https://example.com',
      model: 'mock',
    );
    const settings = CompanionSettings(
      profileId: 'mock',
      strict: true,
      recall: false,
    );
    await repo.saveProfile(profile);
    await repo.saveSettings(id, settings);
    await vault.write('mock', 'fake');
    final captured = <List<Map<String, String>>>[];
    final first = pages.first.page;
    final session = CompanionSession(
      repo,
      vault,
      requestFactory: () => ImmediateRequest(captured.add),
      scopeCheck: (source, _) => store.permitsSource(
        id,
        SourceRange(source.start, source.end),
        visible: [SourceRange(0, first.unitEnd)],
        position: 0,
      ),
    );
    addTearDown(session.dispose);
    final source = await store.selection(id, 0, first.end);
    await store.saveTextFilters(id, [const TextFilterRule('广告链接')]);
    await session.explain(source, settings);
    expect(captured.length, 1);
    expect(jsonDecode(captured.single.last['content']!)['选文'], '银狐过桥。');
    final old = session.current!;
    await session.explain(source, settings, parentId: old.id);
    expect(captured.length, 2);
    expect((await repo.byId(old.id))!.content, '后续回答');
    final unread = pages[1].page;
    await expectLater(
      session.explain(
        await store.selection(id, unread.start, unread.end),
        settings,
      ),
      throwsStateError,
    );
    expect(captured.length, 2);
    expect(captured.toString(), isNot(contains('秘密')));
    expect((await store.readStatistics(id)).units, 0);
  });
  test('PDF page anchors and history use source pages independently of canonical text units, including scanned pages', () async {
    final repo = ShelfRepository(store, Directory.systemTemp);
    expect(await repo.pdfPosition(id), 0);
    await repo.savePdfPosition(id, 2);
    await store.recordReadingVisit(id, 'pdf:session', 2);
    expect(await repo.pdfPosition(id), 2);
    final visit = (await store.readingVisits()).single;
    expect(visit.kind, 'pdf');
    expect(visit.position, 2);
    expect(visit.units, 4);
    expect(
      (await store.readingState(id)).offset,
      0,
      reason: 'Canonical text state is not replaced with a page ordinal',
    );
    expect((await store.pdfPage(id, 2))!.hasText, false);
    await expectLater(repo.savePdfPosition(id, 4), throwsArgumentError);
    await expectLater(
      store.recordReadingVisit(id, 'pdf:session', 4),
      throwsArgumentError,
    );
    expect((await store.readStatistics(id)).units, 0);
  });
  test('PDF legacy page anchors upgrade without overwriting per-book options or filters', () async {
    final repo = ShelfRepository(store, Directory.systemTemp);
    await store.customStatement(
      'INSERT INTO reading_options(book_id,config) VALUES(?,?)',
      [
        id,
        jsonEncode({'pdfPage': 2, 'customSentinel': 'keep'}),
      ],
    );
    expect((await repo.pdfAnchor(id)).page, 2);
    expect((await repo.pdfAnchor(id)).zoomRatio, isNull);
    await repo.savePdfReading(
      id,
      const PdfReadingOptions(mode: 'paged', fit: 'page'),
    );
    await repo.savePdfAnchor(
      id,
      const PdfPosition(3, fraction: .37, xFraction: -.1, zoomRatio: 1.8),
    );
    final read = await repo.pdfAnchor(id);
    expect(read.page, 3);
    expect(read.fraction, .37);
    expect(read.xFraction, -.1);
    expect(read.zoomRatio, 1.8);
    expect(
      await repo.pdfReading(id),
      const PdfReadingOptions(mode: 'paged', fit: 'page'),
    );
    final config = jsonDecode(
      (await store
              .customSelect(
                'SELECT config FROM reading_options WHERE book_id=?',
                variables: [Variable(id)],
              )
              .getSingle())
          .read<String>('config'),
    ) as Map;
    expect(config['customSentinel'], 'keep');
    expect(config['pdfPage'], 3);
    final other = await store.addBook('other PDF', 'other.pdf', kind: 'pdf');
    expect(await repo.pdfReading(other), const PdfReadingOptions());
    expect((await repo.pdfAnchor(other)).page, 0);
    expect((await store.readStatistics(id)).units, 0);
    await expectLater(
      repo.savePdfAnchor(id, const PdfPosition(4)),
      throwsArgumentError,
    );
    await expectLater(
      repo.savePdfAnchor(id, const PdfPosition(0, fraction: double.nan)),
      throwsArgumentError,
    );
  });
}
