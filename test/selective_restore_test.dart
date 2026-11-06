import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/cross_book_scope.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

void main() {
  late Directory fixture, localRoot, incomingRoot;
  late ReaderStore local, incoming;
  late SelectiveRestore service;
  var sequence = 0;
  setUp(() async {
    fixture = await Directory.systemTemp.createTemp('bandu-selective-restore-');
    localRoot = await Directory('${fixture.path}/local').create();
    incomingRoot = await Directory('${fixture.path}/incoming').create();
    local = ReaderStore(File('${localRoot.path}/reader.sqlite'));
    incoming = ReaderStore(File('${incomingRoot.path}/reader.sqlite'));
    service = SelectiveRestore(local, localRoot, localRoot);
  });
  tearDown(() async {
    await local.close();
    await incoming.close();
    if (!fixture.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-selective-restore-')) {
      throw StateError('Unexpected fixture');
    }
    await fixture.delete(recursive: true);
  });
  Future<int> seed(ReaderStore store, Directory root, String text) async {
    final file = File('${root.path}/originals/source-${sequence++}.txt');
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
    final id = await store.addBook('相同书名', file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    final bytes = utf8.encode(text);
    await store.saveOriginalFingerprint(
      id,
      '来源.txt',
      'txt',
      SourceFingerprint('${sha256.convert(bytes)}', bytes.length),
    );
    return id;
  }

  Future<BackupPreview> inspect() async {
    final backup = LibraryBackup(incoming, incomingRoot, incomingRoot);
    final archive = await backup.create(
      Directory('${incomingRoot.path}/export-${sequence++}'),
    );
    return LibraryBackup(local, localRoot, localRoot).inspect(archive);
  }

  Future<int> family(ReaderStore store, int id) async =>
      (await store.bookVersion(id)).familyId;
  RestoreDecision copy(int id) =>
      RestoreDecision(familyId: id, action: RestoreAction.copy);

  Future<void> crossSummary(
    ReaderStore store,
    int owner,
    List<Idea> notes,
  ) async {
    final settings = const CompanionSettings(profileId: 'historical-offline');
    final run = await IdeaRepository(store).createRun(
      bookId: owner,
      kind: 'summary',
      question: '跨书总结',
      snapshot: jsonEncode({
        'ids': [for (final note in notes) note.id],
        'notes': [for (final note in notes) note.snapshot()],
        'crossBook': true,
        'sourceBooks': [
          for (final book in notes.map((note) => note.bookId).toSet())
            IdeaSourceBook(
              book,
              settings,
              (await store.filterPolicy(book)).version,
            ).toJson(),
        ],
        'filterVersion': (await store.filterPolicy(owner)).version,
      }),
      settings: jsonEncode(settings.toJson()),
      model: 'synthetic',
    );
    await IdeaRepository(store).output(run.id, '历史跨书总结', 'complete', '', null);
  }

  test('copy separates colliding IDs and profiles, retains local notes and ciphertext, maps source and draft context', () async {
    final existing = await seed(local, localRoot, '本机原文');
    final book = await seed(incoming, incomingRoot, '备份原文');
    await IdeaRepository(local).add(existing, '本机点子', []);
    const profile = ApiProfile(
      id: 'offline',
      name: '同名接口',
      baseUrl: 'https://example.invalid',
      model: 'synthetic',
      isDefault: true,
    );
    await AiRepository(local).saveProfile(profile);
    await AiRepository(incoming).saveProfile(profile);
    await AiRepository(incoming)
        .saveSettings(book, const CompanionSettings(profileId: 'offline'));
    final attachment = IdeaAttachment.original(
      await incoming.selection(book, 0, 4),
      filterVersion: (await incoming.filterPolicy(book)).version,
    );
    final note = await IdeaRepository(incoming)
        .add(book, '导入点子', [], attachments: [attachment]);
    await IdeaRepository(incoming).saveDraft(
      'new:$book:0',
      jsonEncode({
        'title': '',
        'body': '未完成',
        'tags': '',
        'context': {
          'explanation': null,
          'excerpt': '',
          'attachments': [attachment.toJson()],
        },
      }),
    );
    final secret = File('${localRoot.path}/secrets/offline.secret');
    await secret.parent.create();
    await secret.writeAsString('synthetic-os-ciphertext');
    final preview = await inspect(), chosen = await family(incoming, book);
    final review = await service.review(preview, [copy(chosen)]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    await service.activate(merged, review);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final books = await restored
          .customSelect('SELECT id,path FROM books ORDER BY id')
          .get();
      expect(books.length, 2);
      final newBook = books.last.read<int>('id');
      expect(newBook, isNot(existing));
      expect((await restored.selection(existing, 0, 4)).text, '本机原文');
      expect((await restored.selection(newBook, 0, 4)).text, '备份原文');
      expect(
        await File(books.last.read<String>('path')).readAsString(),
        '备份原文',
      );
      final notes = await restored
          .customSelect('SELECT * FROM ideas ORDER BY id')
          .get();
      expect(notes.map((r) => r.read<String>('body')), ['本机点子', '导入点子']);
      expect(notes.last.read<int>('id'), isNot(note.id));
      expect(
        jsonDecode(notes.last.read<String>('attachments')).single['book'],
        newBook,
      );
      expect(
        jsonDecode(
          await IdeaRepository(restored).draft('new:$newBook:0'),
        )['body'],
        '未完成',
      );
      final profiles = await restored
          .customSelect('SELECT id FROM api_profiles')
          .get();
      expect(profiles.length, 2);
      expect(profiles.map((p) => p.read<String>('id')), contains('offline'));
      expect(
        (await AiRepository(restored).settings(newBook)).profileId,
        isNot('offline'),
      );
      expect(
        await File('${merged.directory}/secrets/offline.secret').readAsString(),
        'synthetic-os-ciphertext',
      );
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored.close();
    }
    expect((await activeLibrary(localRoot)).path, merged.directory);
    expect((await local.selection(existing, 0, 4)).text, '本机原文');
  });

  test('cross-book embedded source dependency is explicit and never imports an unselected book', () async {
    await seed(local, localRoot, '本机');
    final one = await seed(incoming, incomingRoot, '甲书原文'),
        two = await seed(incoming, incomingRoot, '乙书原文');
    final notes = IdeaRepository(incoming);
    final first = await notes.add(one, '甲书想法', []),
        second = await notes.add(two, '乙书想法', []);
    await crossSummary(incoming, one, [first, second]);
    final preview = await inspect();
    final review = await service.review(preview, [
      copy(await family(incoming, one)),
    ]);
    expect(review.canPrepare, false);
    expect(review.blockers.join(), contains('未选择'));
    await expectLater(service.prepare(preview, review), throwsFormatException);
    final complete = await service.review(preview, [
      copy(await family(incoming, one)),
      copy(await family(incoming, two)),
    ]);
    expect(complete.blockers, isEmpty);
    final merged = await service.prepare(preview, complete);
    final db = sql.sqlite3.open('${merged.directory}/reader.sqlite');
    try {
      expect(db.select('SELECT count(*) n FROM books').single['n'], 3);
      expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      db.close();
    }
    expect((await activeLibrary(localRoot)).path, localRoot.path);
  });

  test('replace is explicit, retains unrelated records and rejects outside incoming references', () async {
    final target = await seed(local, localRoot, '被替换'),
        other = await seed(local, localRoot, '保留本书');
    final source = await seed(incoming, incomingRoot, '新备份');
    final localNotes = IdeaRepository(local);
    final outside = await localNotes.add(other, '保留点子', []);
    final inside = await localNotes.add(target, '目标点子', []);
    await crossSummary(local, other, [outside, inside]);
    final preview = await inspect();
    final decision = RestoreDecision(
      familyId: await family(incoming, source),
      action: RestoreAction.replace,
      targetFamilyId: await family(local, target),
    );
    final blocked = await service.review(preview, [decision]);
    expect(blocked.blockers.join(), contains('仍引用'));
    await localNotes.edit(
      outside.id,
      title: '',
      body: '保留点子',
      tags: [],
      attachments: [],
    );
    // The frozen cross-book summary deliberately retains the old source even
    // after editing the current note; replacement must continue to refuse.
    expect((await service.review(preview, [decision])).canPrepare, false);
    final merged = await service.prepare(
      preview,
      await service.review(preview, [copy(await family(incoming, source))]),
    );
    expect(await File('${merged.directory}/reader.sqlite').exists(), true);
    expect((await localNotes.byId(outside.id))!.body, '保留点子');
  });

  test(
    'unreferenced replacement deletes only selected family in offline result',
    () async {
      final target = await seed(local, localRoot, '被替换'),
          other = await seed(local, localRoot, '保留本书');
      final source = await seed(incoming, incomingRoot, '新备份');
      await IdeaRepository(local).add(target, '目标本机点子', []);
      await IdeaRepository(local).add(other, '其他点子', []);
      final preview = await inspect();
      final review = await service.review(preview, [
        RestoreDecision(
          familyId: await family(incoming, source),
          action: RestoreAction.replace,
          targetFamilyId: await family(local, target),
        ),
      ]);
      expect(review.blockers, isEmpty);
      expect(review.replacedBooks, 1);
      final merged = await service.prepare(preview, review);
      final db = sql.sqlite3.open('${merged.directory}/reader.sqlite');
      try {
        expect(db.select('SELECT body FROM ideas').single['body'], '其他点子');
        expect(db.select('SELECT count(*) n FROM books').single['n'], 2);
      } finally {
        db.close();
      }
      expect(
        (await local.customSelect('SELECT count(*) n FROM ideas').getSingle())
            .read<int>('n'),
        2,
      );
    },
  );

  test('local writes invalidate preview and activation even when book count stays unchanged', () async {
    final existing = await seed(local, localRoot, '本机');
    final source = await seed(incoming, incomingRoot, '备份');
    final preview = await inspect(),
        choices = [copy(await family(incoming, source))];
    final review = await service.review(preview, choices);
    await IdeaRepository(local).saveDraft('new:$existing:0', '晚来的草稿');
    await expectLater(
      service.prepare(preview, review),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('变化'),
        ),
      ),
    );
    final fresh = await service.review(preview, choices),
        merged = await service.prepare(preview, fresh);
    await local.saveReadingState(existing, const ReadingState(offset: 1));
    await expectLater(
      service.activate(merged, fresh),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('变化'),
        ),
      ),
    );
    expect((await activeLibrary(localRoot)).path, localRoot.path);
    expect(await IdeaRepository(local).draft('new:$existing:0'), '晚来的草稿');
  });

  test('staged result tampering, skip-all and cancellation never publish activation', () async {
    await seed(local, localRoot, '本机');
    final source = await seed(incoming, incomingRoot, '备份');
    final preview = await inspect();
    expect((await service.review(preview, [])).canPrepare, false);
    await expectLater(
      service.catalog(preview, cancelled: () => true),
      throwsFormatException,
    );
    final review = await service.review(preview, [
      copy(await family(incoming, source)),
    ]);
    final merged = await service.prepare(preview, review);
    final db = sql.sqlite3.open('${merged.directory}/reader.sqlite');
    db.execute("UPDATE books SET title='被篡改'");
    db.close();
    await expectLater(service.activate(merged, review), throwsFormatException);
    expect((await activeLibrary(localRoot)).path, localRoot.path);
    expect(
      await Directory('${localRoot.path}/library-activations').exists(),
      false,
    );
  });

  test(
    'whole version family keeps parent chain and removed old source absent',
    () async {
      await seed(local, localRoot, '本机');
      final old = await seed(incoming, incomingRoot, '旧原文'),
          current = await seed(incoming, incomingRoot, '序言。旧原文');
      await SourceVersions(
        incoming,
        Directory('${incomingRoot.path}/originals'),
      ).publish(
        await SourceVersions(
          incoming,
          Directory('${incomingRoot.path}/originals'),
        ).prepare(old),
        current,
      );
      await IdeaRepository(incoming).add(old, '旧版想法', []);
      final cleanup = SourceCleanup(incoming, incomingRoot);
      await cleanup.commit(await cleanup.inspect(old));
      final preview = await inspect(),
          review = await service.review(preview, [
            copy(await family(incoming, current)),
          ]);
      expect(review.selectedBooks, 2);
      expect(review.selectedFamilies, 1);
      expect(review.blockers, isEmpty);
      final merged = await service.prepare(preview, review);
      final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
      try {
        final versions = await restored
            .customSelect('SELECT * FROM book_versions WHERE revision=2')
            .get();
        final row = versions.single,
            oldId = row.read<int>('parent_book_id'),
            currentId = row.read<int>('book_id');
        expect(await restored.sourceRemoved(oldId), true);
        expect(await restored.sourceRemoved(currentId), false);
        final removed = await restored
            .customSelect('SELECT path FROM books WHERE id=$oldId')
            .getSingle();
        expect(await File(removed.read<String>('path')).exists(), false);
        expect((await restored.bookVersion(oldId)).currentBookId, currentId);
        expect(
          (await restored.customSelect('SELECT body FROM ideas').getSingle())
              .read<String>('body'),
          '旧版想法',
        );
      } finally {
        await restored.close();
      }
    },
  );
}
