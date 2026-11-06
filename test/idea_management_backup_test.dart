import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'helpers/legacy_schema.dart';

void main() {
  test('schema18 upgrade preserves recovery snapshot and old ideas with safe defaults', () async {
    final root = await Directory.systemTemp.createTemp('bandu-idea-migration-');
    final file = File('${root.path}/reader.sqlite');
    var store = ReaderStore(file);
    try {
      final book = await store.addBook('旧点子', '/synthetic.txt');
      final note = await IdeaRepository(store).add(book, '升级前正文', ['人物']);
      await store.close();
      final legacy = sqlite3.open(file.path);
      removeFutureFixtureTables(legacy, 18);
      legacy.execute('PRAGMA user_version=18');
      legacy.close();
      final snapshot = await snapshotBeforeUpgrade(file.path);
      expect(snapshot, isNotNull);
      final old = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
      try {
        expect(old.select('PRAGMA user_version').single.values.single, 18);
        expect(old.select('SELECT body FROM ideas').single['body'], '升级前正文');
        expect(
          old
              .select('PRAGMA table_info(ideas)')
              .any((r) => r['name'] == 'title'),
          false,
        );
      } finally {
        old.close();
      }
      store = ReaderStore(file);
      final repository = IdeaRepository(store),
          upgraded = (await IdeaRepository(store).byId(note.id))!;
      expect(upgraded.body, '升级前正文');
      expect(upgraded.title, isEmpty);
      expect(upgraded.favorite, false);
      expect(upgraded.deleted, false);
      await repository.edit(note.id, title: '新标题', body: '修改', tags: []);
      expect((await repository.revisions(note.id)).single['body'], '升级前正文');
      expect(await snapshotBeforeUpgrade(file.path), isNull);
    } finally {
      await store.close();
      if (root.absolute.parent.path == Directory.systemTemp.absolute.path &&
          root.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('bandu-idea-migration-')) {
        await root.delete(recursive: true);
      }
    }
  });
  test('full backup restores archived favorite and revision text; permanent book removal clears dependent revisions', () async {
    final root = await Directory.systemTemp.createTemp('bandu-idea-backup-');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    ReaderStore? copy;
    try {
      final original = File('${root.path}/originals/source.txt');
      await original.parent.create(recursive: true);
      await original.writeAsString('银狐原文');
      final book = await store.addBook('银狐', original.path);
      await store.addBlocks(book, [const TextBlock(0, 0, '银狐原文')]);
      await store.setState(book, 'ready');
      final repository = IdeaRepository(store),
          note = await IdeaRepository(store).add(book, '旧想法', [], title: '旧标题');
      await repository.edit(note.id, title: '新标题', body: '新想法', tags: ['种族']);
      await repository.favorite(note.id, true);
      await repository.archive(note.id, true);
      await AiRepository(store)
          .saveSettings(book, const CompanionSettings(ideaMode: '质疑检查'));
      final backup = LibraryBackup(store, root, root);
      final preview = await backup.inspect(
        await backup.create(Directory('${root.path}/work')),
      );
      expect(preview.metadata['schema'], readerSchemaVersion);
      copy = ReaderStore(File('${preview.directory}/reader.sqlite'));
      final restored = IdeaRepository(copy),
          item = (await IdeaRepository(copy).byId(note.id))!;
      expect(item.title, '新标题');
      expect(item.body, '新想法');
      expect(item.favorite, true);
      expect(item.deleted, true);
      expect((await AiRepository(copy).settings(book)).ideaMode, '质疑检查');
      expect((await restored.revisions(note.id)).single['body'], '旧想法');
      expect(await restored.list(), isEmpty);
      await restored.archive(note.id, false);
      expect((await restored.list()).single.id, note.id);
      final shelf = ShelfRepository(copy, Directory(preview.directory));
      await shelf.trash(book, true);
      await shelf.purge(book);
      expect(
        (await copy
                .customSelect('SELECT COUNT(*) n FROM idea_revisions')
                .getSingle())
            .read<int>('n'),
        0,
      );
      expect(
        (await copy.customSelect('PRAGMA foreign_key_check').get()),
        isEmpty,
      );
    } finally {
      await copy?.close();
      await store.close();
      if (root.absolute.parent.path == Directory.systemTemp.absolute.path &&
          root.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('bandu-idea-backup-')) {
        await root.delete(recursive: true);
      }
    }
  });
}
