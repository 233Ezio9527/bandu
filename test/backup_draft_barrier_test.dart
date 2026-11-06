import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

class _SnapshotStore extends ReaderStore {
  _SnapshotStore(super.file);
  void Function()? snapshotStarted;
  String? capturedDraft;

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    if (statement != 'VACUUM INTO ?' || snapshotStarted == null) {
      return super.customStatement(statement, args);
    }
    // Observe the real SQLite snapshot before releasing the pending UI write.
    await super.customStatement(statement, args);
    final snapshot = sql.sqlite3.open(args!.single as String);
    try {
      capturedDraft = snapshot
          .select("SELECT body FROM idea_drafts WHERE name='new:1:0'")
          .single['body'] as String;
    } finally {
      snapshot.close();
      snapshotStarted!();
    }
  }
}

void main() {
  for (final selective in [false, true]) {
    test(
      '${selective ? 'selective restore' : 'full backup'} snapshots include an already queued route draft',
      () async {
        final fixture = await Directory.systemTemp.createTemp(
          'bandu-draft-snapshot-',
        );
        final root = await Directory('${fixture.path}/local').create();
        final store = _SnapshotStore(File('${root.path}/reader.sqlite'));
        final incomingRoot = await Directory('${fixture.path}/incoming').create();
        final incoming = ReaderStore(
          File('${incomingRoot.path}/reader.sqlite'),
        );
        final release = Completer<void>(), entered = Completer<void>();
        Timer? boundedRelease;
        Future<void>? write;
        try {
          Future<void> seed(ReaderStore target, Directory directory) async {
            final source = File('${directory.path}/originals/text.txt');
            await source.parent.create(recursive: true);
            await source.writeAsString('用于备份草稿顺序验证的原文。');
            final book = await target.addBook('草稿快照', source.path);
            await target.addBlocks(book, [const TextBlock(0, 0, '验证原文')]);
            await target.setState(book, 'ready');
          }

          await seed(store, root);
          final notes = IdeaRepository(store);
          await notes.saveDraft('new:1:0', 'earlier draft');
          BackupPreview? preview;
          if (selective) {
            await seed(incoming, incomingRoot);
            final archive = await LibraryBackup(
              incoming,
              incomingRoot,
              incomingRoot,
            ).create(Directory('${incomingRoot.path}/export'));
            preview = await LibraryBackup(store, root, root).inspect(archive);
          }

          write = DraftIoQueue.run(store, 'idea-draft:new:1:0', () async {
            entered.complete();
            await release.future;
            await notes.saveDraft('new:1:0', 'last input before navigation');
          });
          await entered.future;
          store.snapshotStarted = () {
            if (!release.isCompleted) release.complete();
          };
          // A correct implementation waits for the queued write; release it
          // independently after a bounded hold. The assertion inspects SQLite
          // bytes, rather than treating elapsed time as proof of correctness.
          boundedRelease = Timer(const Duration(seconds: 1), () {
            if (!release.isCompleted) release.complete();
          });
          if (selective) {
            await SelectiveRestore(store, root, root).catalog(preview!);
          } else {
            final archive = await LibraryBackup(
              store,
              root,
              root,
            ).create(Directory('${root.path}/export'));
            final restored = await LibraryBackup(store, root, root).inspect(
              archive,
            );
            final snapshot = sql.sqlite3.open(
              '${restored.directory}/reader.sqlite',
            );
            try {
              expect(
                snapshot.select('SELECT body FROM idea_drafts').single['body'],
                'last input before navigation',
              );
            } finally {
              snapshot.close();
            }
          }
          await write;
          expect(store.capturedDraft, 'last input before navigation');
          expect(await notes.draft('new:1:0'), 'last input before navigation');
          expect((await activeLibrary(root)).path, root.path);
          expect((await store.usageTotals()).attempts, 0);
        } finally {
          boundedRelease?.cancel();
          if (!release.isCompleted) release.complete();
          await write;
          await store.close();
          await incoming.close();
          await fixture.delete(recursive: true);
        }
      },
    );
  }
}
