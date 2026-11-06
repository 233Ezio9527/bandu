import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

void main() {
  late Directory root;
  late ReaderStore store;
  late IdeaRepository notes;
  late IdeaSession session;
  late Idea one, two;
  late IdeaAttachment attachment;
  late IdeaRun run;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-idea-context-backup-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    notes = IdeaRepository(store);
    final ai = AiRepository(store);
    final ids = <int>[];
    for (final name in ['甲', '乙']) {
      final file = File('${root.path}/originals/$name.txt');
      await file.parent.create(recursive: true);
      await file.writeAsString('银狐守桥。');
      final id = await store.addBook(name, file.path);
      ids.add(id);
      await store.addBlocks(id, [const TextBlock(0, 0, '银狐守桥。')]);
      await store.markRead(id, [const SourceRange(0, 5)]);
      await store.saveReadingState(id, const ReadingState(offset: 5));
      await ai.saveSettings(id, const CompanionSettings(profileId: 'offline'));
    }
    await ai.saveProfile(
      const ApiProfile(
        id: 'offline',
        name: '离线',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
        isDefault: true,
      ),
    );
    attachment = IdeaAttachment.original(
      await store.selection(ids.first, 0, 5),
      filterVersion: (await store.filterPolicy(ids.first)).version,
    );
    one = await notes.add(ids.first, '甲书猜想', [], attachments: [attachment]);
    two = await notes.add(ids.last, '乙书猜想', []);
    session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values['offline'] = 'synthetic-only',
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest((_) {}),
    );
    await session.summarizeAcrossBooks(ids.first, [one.id, two.id]);
    run = session.current!;
    await notes.edit(
      one.id,
      title: '',
      body: one.body,
      tags: [],
      attachments: [],
    );
    await notes.saveDraft(
      'new:${one.bookId}:0',
      jsonEncode({
        'body': '未完成想法',
        'title': '',
        'tags': '',
        'context': {
          'explanation': null,
          'excerpt': '',
          'attachments': [attachment.toJson()],
        },
      }),
    );
  });
  tearDown(() async {
    session.dispose();
    await store.close();
    if (root.absolute.parent.path != Directory.systemTemp.absolute.path ||
        !root.path
            .split(Platform.pathSeparator)
            .last
            .startsWith('bandu-idea-context-backup-')) {
      throw StateError('Unexpected fixture root');
    }
    await root.delete(recursive: true);
  });

  test('full backup round-trip preserves removed contexts, drafts and cross-book snapshots', () async {
    final backup = LibraryBackup(store, root, root);
    final preview = await backup.inspect(
      await backup.create(Directory('${root.path}/backup')),
    );
    final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      final repository = IdeaRepository(restored);
      expect((await repository.byId(one.id))!.attachments, isEmpty);
      expect(
        jsonDecode(
          (await repository.revisions(one.id)).single['context']! as String,
        )['attachments'].single['key'],
        attachment.key,
      );
      expect(
        jsonDecode(
          await repository.draft('new:${one.bookId}:0'),
        )['context']['attachments'].single['key'],
        attachment.key,
      );
      final savedRun = (await repository.run(run.id))!;
      expect(savedRun.snapshot, run.snapshot);
      expect(summarySnapshotNotes(savedRun).map((note) => note.bookId), [
        one.bookId,
        two.bookId,
      ]);
      expect(
        summarySnapshotNotes(savedRun).first.attachments.single.sourceHash,
        attachment.sourceHash,
      );
    } finally {
      await restored.close();
    }
  });

  test(
    'Markdown and JSON include historical context and source coordinates',
    () async {
      final md = await exportIdeas(
        store,
        Directory('${root.path}/md'),
        json: false,
      );
      final text = await md.readAsString();
      expect(text, contains('UTF-16 [0, 5)'));
      expect(text, contains(attachment.sourceHash));
      expect(text, contains('来源书 #${two.bookId}'));
      expect(text, contains('修改前版本'));
      final jsonFile = await exportIdeas(
        store,
        Directory('${root.path}/json'),
        json: true,
      );
      final exported = jsonDecode(await jsonFile.readAsString()) as Map;
      expect(
        jsonDecode(
          (exported['revisions'] as List).single['context'],
        )['attachments'].single['key'],
        attachment.key,
      );
      expect(
        jsonDecode((exported['runs'] as List).single['snapshot'])['crossBook'],
        true,
      );
    },
  );

  for (final target in ['live-owner', 'revision', 'draft', 'summary-scope']) {
    test(
      'backup rejects malformed $target context without changing the source',
      () async {
        switch (target) {
          case 'live-owner':
            final wrong = attachment.toJson()..['book'] = two.bookId;
            await store.customStatement(
              'UPDATE ideas SET attachments=? WHERE id=?',
              [
                jsonEncode([wrong]),
                one.id,
              ],
            );
          case 'revision':
            await store.customStatement(
              "UPDATE idea_revisions SET context='[]'",
            );
          case 'draft':
            await notes.saveDraft('new:${one.bookId}:0', '{"context":[]}');
          case 'summary-scope':
            final snapshot = jsonDecode(run.snapshot) as Map;
            (snapshot['sourceBooks'] as List).removeLast();
            await store.customStatement(
              'UPDATE idea_runs SET snapshot=? WHERE id=?',
              [jsonEncode(snapshot), run.id],
            );
        }
        final backup = LibraryBackup(store, root, root);
        await expectLater(
          backup.create(Directory('${root.path}/invalid')),
          throwsFormatException,
        );
        expect((await store.selection(one.bookId, 0, 5)).text, attachment.text);
      },
    );
  }
}
