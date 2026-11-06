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

void main() {
  for (final latest in ['latest local input after prepare', '']) {
    test(
      'final activation waits for queued local draft ${latest.isEmpty ? 'clear' : 'write'} and rejects the stale prepared library',
      () async {
        final fixture = await Directory.systemTemp.createTemp(
          'bandu-activate-draft-',
        );
        final root = await Directory('${fixture.path}/local').create();
        final incomingRoot = await Directory('${fixture.path}/incoming')
            .create();
        final store = ReaderStore(File('${root.path}/reader.sqlite'));
        final incoming = ReaderStore(
          File('${incomingRoot.path}/reader.sqlite'),
        );
        final release = Completer<void>(), entered = Completer<void>();
        Future<void>? write;
        Timer? boundedRelease;
        try {
          Future<int> seed(
            ReaderStore target,
            Directory directory,
            String text,
          ) async {
            final original = File('${directory.path}/originals/text.txt');
            await original.parent.create();
            await original.writeAsString(text);
            final book = await target.addBook(text, original.path);
            await target.addBlocks(book, [TextBlock(0, 0, text)]);
            await target.setState(book, 'ready');
            return book;
          }

          final localBook = await seed(
            store,
            root,
            'unselected local original',
          );
          final incomingBook = await seed(
            incoming,
            incomingRoot,
            'copied incoming original',
          );
          final notes = IdeaRepository(store);
          final draftName = 'new:$localBook:0';
          await notes.saveDraft(draftName, 'reviewed local draft');
          final archive = await LibraryBackup(
            incoming,
            incomingRoot,
            incomingRoot,
          ).create(Directory('${incomingRoot.path}/export'));
          final preview = await LibraryBackup(
            store,
            root,
            root,
          ).inspect(archive);
          final service = SelectiveRestore(store, root, root);
          final review = await service.review(preview, [
            RestoreDecision(
              familyId: (await incoming.bookVersion(incomingBook)).familyId,
              action: RestoreAction.copy,
            ),
          ]);
          expect(review.canPrepare, true);
          final merged = await service.prepare(preview, review);
          String preparedDraft() {
            final db = sql.sqlite3.open(
              '${merged.directory}/reader.sqlite',
              mode: sql.OpenMode.readOnly,
            );
            try {
              return db.select('SELECT body FROM idea_drafts WHERE name=?', [
                    draftName,
                  ]).single['body']
                  as String;
            } finally {
              db.close();
            }
          }

          expect(preparedDraft(), 'reviewed local draft');
          write = DraftIoQueue.run(store, 'idea-draft:$draftName', () async {
            entered.complete();
            await release.future;
            await notes.saveDraft(draftName, latest);
          });
          await entered.future;
          // The bounded release lets a correct activation drain the queue. An
          // incorrect early activation releases immediately so the final SQL and
          // actual activation marker expose which library received the new input.
          final activation = service
              .activate(merged, review)
              .then<Object?>(
                (_) => null,
                onError: (Object error, StackTrace stack) => error,
              );
          unawaited(
            activation.then<void>((_) {
              if (!release.isCompleted) release.complete();
            }),
          );
          boundedRelease = Timer(const Duration(seconds: 2), () {
            if (!release.isCompleted) release.complete();
          });
          final error = await activation;
          await write;
          expect(
            {
              'rejectedBecauseLocalLibraryChanged':
                  error is FormatException &&
                  error.message.toString().contains('当前书库已变化'),
              'activeRoot': (await activeLibrary(root)).path,
              'currentLocalDraft': await notes.draft(draftName),
              'preparedDraft': preparedDraft(),
              'networkAttempts': (await store.usageTotals()).attempts,
            },
            {
              'rejectedBecauseLocalLibraryChanged': true,
              'activeRoot': root.path,
              'currentLocalDraft': latest,
              'preparedDraft': 'reviewed local draft',
              'networkAttempts': 0,
            },
          );
        } finally {
          boundedRelease?.cancel();
          if (!release.isCompleted) release.complete();
          await write;
          await store.close();
          await incoming.close();
          if (!fixture.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('bandu-activate-draft-')) {
            throw StateError('Unexpected fixture');
          }
          await fixture.delete(recursive: true);
        }
      },
    );
  }
}
