import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

void main() {
  for (final kind in ['new', 'reply']) {
    test(
      'purge cannot leave a queued $kind draft for a reused identity',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'bandu-purge-draft-',
        );
        final store = ReaderStore(File('${root.path}/reader.sqlite'));
        final entered = Completer<void>(), release = Completer<void>();
        Future<void>? write;
        Timer? fallback;
        try {
          Future<int> seed(String name) async {
            final source = File('${root.path}/originals/$name.txt');
            await source.parent.create(recursive: true);
            await source.writeAsString('owned synthetic original');
            final id = await store.addBook(name, source.path);
            await store.addBlocks(id, [
              const TextBlock(0, 0, 'owned synthetic original'),
            ]);
            await store.setState(id, 'ready');
            return id;
          }

          final book = await seed('before');
          final notes = IdeaRepository(store),
              shelf = ShelfRepository(store, root);
          final idea = await notes.add(book, 'owned old note', []);
          final name = kind == 'new' ? 'new:$book:0' : 'reply:${idea.id}';
          await notes.saveDraft(name, 'stored draft before purge');
          write = DraftIoQueue.run(store, 'idea-draft:$name', () async {
            entered.complete();
            await release.future;
            await notes.saveDraft(name, 'old route last input');
          });
          await entered.future;
          await shelf.trash(book, true);
          final purge = shelf.purge(book);
          unawaited(
            purge.then<void>((_) {
              if (!release.isCompleted) release.complete();
            }),
          );
          fallback = Timer(const Duration(seconds: 2), () {
            if (!release.isCompleted) release.complete();
          });
          await purge;
          await write;
          final replacement = await seed('replacement');
          final replacementIdea = await notes.add(replacement, 'new note', []);
          final replacementName = kind == 'new'
              ? 'new:$replacement:0'
              : 'reply:${replacementIdea.id}';
          final raw = sql.sqlite3.open(
            '${root.path}/reader.sqlite',
            mode: sql.OpenMode.readOnly,
          );
          late List<Map<String, Object?>> rows;
          try {
            rows = raw
                .select('SELECT name,body FROM idea_drafts ORDER BY name')
                .map((r) => Map<String, Object?>.from(r))
                .toList();
          } finally {
            raw.close();
          }
          final observed = {
            'kind': kind,
            'bookIdBefore': book,
            'bookIdAfter': replacement,
            'ideaIdBefore': idea.id,
            'ideaIdAfter': replacementIdea.id,
            'draftNameBefore': name,
            'draftNameAfter': replacementName,
            'rows': rows,
            'replacementDraft': await notes.draft(replacementName),
            'aiAttempts': (await store.usageTotals()).attempts,
          };
          expect(
            replacement,
            book,
            reason: 'The test must exercise reused book identity',
          );
          expect(
            replacementIdea.id,
            idea.id,
            reason: 'The test must exercise reused note identity',
          );
          expect(rows, isEmpty, reason: jsonEncode(observed));
          expect(await notes.draft(replacementName), '');
          expect((await store.usageTotals()).attempts, 0);
        } finally {
          fallback?.cancel();
          if (!release.isCompleted) release.complete();
          await write;
          await store.close();
          if (!root.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('bandu-purge-draft-')) {
            throw StateError('Unexpected synthetic fixture');
          }
          await root.delete(recursive: true);
        }
      },
    );
  }
  test(
    'restoring a trashed book while drafts drain still prevents purge',
    () async {
      final fixture = await _Fixture.create();
      final entered = Completer<void>(),
          release = Completer<void>(),
          ready = Completer<void>();
      Future<void>? write;
      try {
        final name = 'new:${fixture.book}:0';
        write = DraftIoQueue.run(fixture.store, 'idea-draft:$name', () async {
          entered.complete();
          await release.future;
          await fixture.notes.saveDraft(
            name,
            'last input retained with restored book',
          );
        });
        await entered.future;
        final shelf = ShelfRepository(
          fixture.store,
          fixture.root,
          beforePurge: () async {
            ready.complete();
          },
        );
        await shelf.trash(fixture.book, true);
        final purge = shelf.purge(fixture.book);
        await ready.future;
        await shelf.trash(fixture.book, false);
        final refused = expectLater(purge, throwsStateError);
        release.complete();
        await refused;
        await write;
        expect((await shelf.byId(fixture.book))!.trashed, false);
        expect(
          await fixture.notes.draft(name),
          'last input retained with restored book',
        );
        expect(
          await File('${fixture.root.path}/originals/local.txt').exists(),
          true,
        );
        expect((await fixture.store.usageTotals()).attempts, 0);
      } finally {
        if (!release.isCompleted) release.complete();
        await write;
        await fixture.close();
      }
    },
  );
  test(
    'purging one owner drains but preserves another book pending draft',
    () async {
      final fixture = await _Fixture.create();
      final entered = Completer<void>(),
          release = Completer<void>(),
          ready = Completer<void>();
      Future<void>? write;
      try {
        final other = await fixture.addBook('other');
        final name = 'new:$other:0';
        write = DraftIoQueue.run(fixture.store, 'idea-draft:$name', () async {
          entered.complete();
          await release.future;
          await fixture.notes.saveDraft(name, 'unselected book last input');
        });
        await entered.future;
        final shelf = ShelfRepository(
          fixture.store,
          fixture.root,
          beforePurge: () async {
            ready.complete();
          },
        );
        await shelf.trash(fixture.book, true);
        final purge = shelf.purge(fixture.book);
        await ready.future;
        release.complete();
        await purge;
        await write;
        expect(await shelf.byId(fixture.book), isNull);
        expect((await shelf.byId(other))!.trashed, false);
        expect(await fixture.notes.draft(name), 'unselected book last input');
        expect(
          await File('${fixture.root.path}/originals/other.txt').exists(),
          true,
        );
        expect((await fixture.store.usageTotals()).attempts, 0);
      } finally {
        if (!release.isCompleted) release.complete();
        await write;
        await fixture.close();
      }
    },
  );
}

class _Fixture {
  _Fixture(this.root, this.store);
  final Directory root;
  final ReaderStore store;
  late final notes = IdeaRepository(store);
  late final int book;
  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('bandu-purge-draft-');
    final fixture = _Fixture(
      root,
      ReaderStore(File('${root.path}/reader.sqlite')),
    );
    fixture.book = await fixture.addBook('local');
    return fixture;
  }

  Future<int> addBook(String name) async {
    final source = File('${root.path}/originals/$name.txt');
    await source.parent.create(recursive: true);
    await source.writeAsString('owned synthetic original');
    final id = await store.addBook(name, source.path);
    await store.addBlocks(id, [
      const TextBlock(0, 0, 'owned synthetic original'),
    ]);
    await store.setState(id, 'ready');
    return id;
  }

  Future<void> close() async {
    await store.close();
    if (!root.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-purge-draft-')) {
      throw StateError('Unexpected synthetic fixture');
    }
    await root.delete(recursive: true);
  }
}
