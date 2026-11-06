import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/attachment_access.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest, DelayedVault;

void main() {
  late ReaderStore store;
  late AiRepository repository;
  late int book;
  const profile = ApiProfile(
    id: 'offline',
    name: '离线',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
  );
  const settings = CompanionSettings(
    profileId: 'offline',
    strict: false,
    recall: false,
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    repository = AiRepository(store);
    book = await store.addBook('文字来源', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '原文内容与自己的想法')]);
    await store.setState(book, 'ready');
    await repository.saveProfile(profile);
    await repository.saveSettings(book, settings);
  });
  tearDown(() async {
    await store.close();
  });

  test('logical comic blocks ordinary explanation even without strict mode or a UI scope callback', () async {
    await store.setShelfMetadata(book, contentType: 'comic');
    var sent = 0;
    final session = CompanionSession(
      repository,
      MemoryVault()..values['offline'] = 'synthetic',
      requestFactory: () => ImmediateRequest((_) {
        sent++;
      }),
    );
    try {
      await expectLater(
        session.explain(await store.selection(book, 0, 4), settings),
        throwsStateError,
      );
      expect(sent, 0);
      expect((await store.usageTotals()).attempts, 0);
      expect(session.current?.error, anyOf(isNull, contains('漫画')));
    } finally {
      session.dispose();
    }
  });

  test('classification revoked while awaiting a key prevents dispatch and preserves no new usage', () async {
    final vault = DelayedVault();
    var sent = 0;
    final session = CompanionSession(
      repository,
      vault,
      requestFactory: () => ImmediateRequest((_) {
        sent++;
      }),
    );
    try {
      final pending = session.explain(
        await store.selection(book, 0, 4),
        settings,
      );
      await vault.ready.future;
      await store.setShelfMetadata(book, contentType: 'comic');
      vault.release.complete('synthetic');
      await pending;
      expect(sent, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      session.dispose();
    }
  });

  test('report text still supports explicit manual explanation with independent history', () async {
    await store.setShelfMetadata(book, contentType: 'report');
    var sent = 0;
    final session = CompanionSession(
      repository,
      MemoryVault()..values['offline'] = 'synthetic',
      requestFactory: () => ImmediateRequest((_) {
        sent++;
      }),
    );
    try {
      await session.explain(await store.selection(book, 0, 4), settings);
      expect(sent, 1);
      expect((await store.usageTotals()).calls, 1);
    } finally {
      session.dispose();
    }
  });

  test(
    'current family classification also governs retained older source versions',
    () async {
      final next = await store.addBook('新版', '/synthetic-next.txt');
      final family = (await store.bookVersion(book)).familyId;
      final unused = (await store.bookVersion(next)).familyId;
      await store.customStatement(
        'UPDATE book_versions SET family_id=?,revision=2,parent_book_id=? WHERE book_id=?',
        [family, book, next],
      );
      await store.customStatement('DELETE FROM book_families WHERE id=?', [
        unused,
      ]);
      await store.customStatement(
        'UPDATE book_families SET current_book_id=? WHERE id=?',
        [next, family],
      );
      await store.setShelfMetadata(next, contentType: 'comic');
      await expectLater(store.requireAiOriginalAllowed(book), throwsStateError);
      await store.setShelfMetadata(next, contentType: 'novel');
      await store.requireAiOriginalAllowed(book);
    },
  );

  for (final legacy in [false, true]) {
    test(
      'ordinary novel discussion accepts a ${legacy ? 'legacy' : 'modern'} ordinary AI attachment and rechecks classification',
      () async {
        final origin = await repository.create(
          await store.selection(book, 0, 4),
          profile,
          settings,
        );
        await repository.save(
          origin.update(content: '旧解释', status: 'complete'),
        );
        final saved = (await repository.byId(origin.id))!;
        final notes = IdeaRepository(store);
        final note = await notes.add(
          book,
          '讨论这个解释',
          [],
          explanationId: legacy ? saved.id : null,
          excerpt: legacy ? '旧解释' : '',
          attachments: legacy
              ? const []
              : [
                  IdeaAttachment.ai(
                    saved,
                    '旧解释',
                    filterVersion: (await store.filterPolicy(book)).version,
                  ),
                ],
        );
        var sent = 0;
        final session = IdeaSession(
          notes,
          repository,
          MemoryVault()..values['offline'] = 'synthetic',
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => ImmediateRequest((_) {
            sent++;
          }),
        );
        try {
          // The default provenance checker must still reject this in strict mode.
          await expectLater(repository.provenanceFor(saved), throwsStateError);
          await session.discuss(note);
          expect(sent, 1);
          expect(session.current?.status, 'complete');
          await store.setShelfMetadata(book, contentType: 'comic');
          await expectLater(session.discuss(note), throwsStateError);
          expect(sent, 1);
          expect((await store.usageTotals()).calls, 1);
        } finally {
          session.dispose();
        }
      },
    );
  }

  test('comic conversion retains local source and explanation viewing but excludes them from AI contexts', () async {
    final source = await store.selection(book, 0, 4);
    final explanation = await repository.create(source, profile, settings);
    await repository.save(
      explanation.update(content: '旧解释', status: 'complete'),
    );
    final item = IdeaAttachment.original(
      source,
      filterVersion: (await store.filterPolicy(book)).version,
    );
    final access = IdeaAttachmentAccess(
      repository,
      checkSource: (_, _) async {},
    );
    await store.setShelfMetadata(book, contentType: 'comic');
    await access.check(item, settings);
    await access.checkExplanation(
      (await repository.byId(explanation.id))!,
      settings,
    );
    await expectLater(
      access.check(item, settings, forDispatch: true),
      throwsStateError,
    );
    await expectLater(
      access.checkExplanation(
        (await repository.byId(explanation.id))!,
        settings,
        forDispatch: true,
      ),
      throwsStateError,
    );
    expect((await repository.byId(explanation.id))!.content, '旧解释');
  });
}
