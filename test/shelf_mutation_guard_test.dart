import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show AllowedArgumentCount;

void main() {
  for (final operation in ['batch', 'edit', 'cover']) {
    test(
      '$operation rolls back staged writes and deletion queues if permission changes during the transaction',
      () async {
        var permitted = true, revocations = 0;
        final store = ReaderStore.forTest(
          NativeDatabase.memory(
            setup: (db) {
              db.createFunction(
                functionName: 'revoke_shelf_permission',
                argumentCount: const AllowedArgumentCount(0),
                directOnly: false,
                function: (_) {
                  permitted = false;
                  revocations++;
                  return null;
                },
              );
            },
          ),
        );
        final shelf = ShelfRepository(store, Directory.systemTemp);
        try {
          final first = await store.addBook('第一本', 'first.txt'),
              second = await store.addBook('第二本', 'second.txt');
          for (final id in [first, second]) {
            await shelf.edit(
              id,
              title: '书$id',
              group: '原组',
              tags: ['原标签'],
              author: '原作者',
              contentType: 'novel',
            );
            await shelf.cover(id, '$id-1.png');
          }
          await store.customStatement('''CREATE TRIGGER revoke_synthetic_shelf AFTER UPDATE ON book_library
          WHEN NEW.tags<>OLD.tags OR NEW.author<>OLD.author OR NEW.cover<>OLD.cover
          BEGIN SELECT revoke_shelf_permission(); END''');
          Future<void> mutate() => switch (operation) {
            'batch' => shelf.batchEdit(
              [first, second],
              group: '新组',
              addTags: ['新标签'],
              canCommit: () => permitted,
            ),
            'edit' => shelf.edit(
              first,
              title: '新书名',
              group: '新组',
              tags: ['新标签'],
              author: '新作者',
              contentType: 'report',
              canCommit: () => permitted,
            ),
            _ => shelf.cover(first, '$first-2.png', canCommit: () => permitted),
          };
          await expectLater(mutate(), throwsFormatException);
          expect(
            revocations,
            greaterThan(0),
            reason:
                'The synthetic checkpoint must run after a real staged UPDATE',
          );
          for (final id in [first, second]) {
            final item = (await shelf.byId(id))!;
            expect(item.book.title, '书$id');
            expect(item.group, '原组');
            expect(item.tags, ['原标签']);
            expect(item.author, '原作者');
            expect(item.contentType, 'novel');
            expect(item.cover, '$id-1.png');
          }
          expect(await shelf.groups(), ['原组']);
          expect(
            (await store
                    .customSelect('SELECT count(*) n FROM file_cleanup')
                    .getSingle())
                .read<int>('n'),
            0,
          );
        } finally {
          await store.close();
        }
      },
    );
  }
}
