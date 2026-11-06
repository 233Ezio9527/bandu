import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/reading_marks_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  late ReaderStore store;
  late int book, other;
  const text = '银狐广告守着石桥。林舟还没有过桥。';
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('书签测试', '/original.txt');
    other = await store.addBook('另一本', '/other.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
  });
  tearDown(() => store.close());

  test('three mark types preserve canonical text, edit independently, delete highlight and keep source', () async {
    final source = await store.selection(book, 0, 9);
    await store.saveQuote(source);
    final note = await store.addReadingMark(
      source,
      kind: 'note',
      label: '动作',
      note: '为什么等在桥边？',
    );
    final bookmark = await store.addReadingMark(source, kind: 'bookmark');
    final rows = await store.readingMarks(book);
    expect(rows.map((m) => m.kind), ['bookmark', 'note', 'highlight']);
    expect(rows.last.quoteId, isNotNull);
    expect(rows.every((m) => m.source.text == source.text), true);
    await store.editReadingMark(book, rows.last.id, label: '第一次出现', note: '补记');
    expect(
      (await store.readingMarks(book, kind: 'highlight')).single.note,
      '补记',
    );
    expect((await store.quotes(book)).single.text, source.text);
    await store.deleteReadingMark(other, note);
    expect((await store.readingMarks(book)).length, 3);
    await expectLater(
      store.editReadingMark(other, note, label: '', note: '别人的书'),
      throwsStateError,
    );
    await store.deleteReadingMark(book, rows.last.id);
    expect(await store.quotes(book), isEmpty);
    await store.deleteReadingMark(book, bookmark);
    expect((await store.readingMarks(book)).single.id, note);
    expect((await store.selection(book, 0, text.length)).text, text);
  });

  test('keyset pages reach all marks, survive insertion and filter by kind without loading a book', () async {
    final source = await store.selection(book, 0, 2);
    for (var i = 0; i < 45; i++) {
      await store.addReadingMark(
        source,
        kind: i.isEven ? 'bookmark' : 'note',
        note: '记录$i',
      );
    }
    final first = await store.readingMarks(book);
    await store.addReadingMark(source, kind: 'bookmark');
    final second = await store.readingMarks(book, before: first.last.id);
    final third = await store.readingMarks(book, before: second.last.id);
    expect([first.length, second.length, third.length], [20, 20, 5]);
    expect(
      {
        ...first.map((m) => m.id),
        ...second.map((m) => m.id),
        ...third.map((m) => m.id),
      }.length,
      45,
    );
    expect(
      (await store.readingMarks(
        book,
        kind: 'note',
      )).every((m) => m.kind == 'note'),
      true,
    );
    expect(await store.readingMarks(other), isEmpty);
  });

  test('filters project mark excerpts without modifying raw quotes or private notes', () async {
    final source = await store.selection(book, 0, 9);
    await store.saveQuote(source);
    await store.addReadingMark(source, kind: 'note', note: '原始想法保留');
    await store.saveTextFilters(book, [const TextFilterRule('广告')]);
    final rows = await store.readingMarks(book);
    expect(rows.every((m) => m.source.text == source.text), true);
    expect(rows.every((m) => !m.source.displayText.contains('广告')), true);
    expect(rows.first.note, '原始想法保留');
    await expectLater(
      store.addReadingMark(
        const SourceSelection(1, 0, 2, '错文'),
        kind: 'bookmark',
      ),
      throwsStateError,
    );
    await expectLater(
      store.addReadingMark(source, kind: 'note'),
      throwsArgumentError,
    );
    await expectLater(
      store.addReadingMark(source, kind: 'bookmark', label: '超' * 121),
      throwsArgumentError,
    );
    await expectLater(
      store.addReadingMark(source, kind: 'bookmark', note: '超' * 8001),
      throwsArgumentError,
    );
    await expectLater(
      store.addReadingMark(source, kind: 'highlight'),
      throwsArgumentError,
    );
    expect((await store.readingMarks(book)).length, 2);
  });

  test('schema 10 snapshot, migration, backup and restore preserve mark metadata and raw source', () async {
    final root = await Directory.systemTemp.createTemp('bandu-marks-upgrade-');
    ReaderStore? fileStore, restored;
    try {
      final original = File(p.join(root.path, 'originals', '1.txt'));
      await original.parent.create(recursive: true);
      await original.writeAsString(text);
      final path = p.join(root.path, 'reader.sqlite');
      fileStore = ReaderStore(File(path));
      final id = await fileStore.addBook('旧书', original.path);
      await fileStore.addBlocks(id, [const TextBlock(0, 0, text)]);
      await fileStore.saveQuote(await fileStore.selection(id, 0, 9));
      await fileStore.close();
      fileStore = null;
      final raw = sqlite3.open(path);
      try {
        removeFutureFixtureTables(raw, 10);
        raw.execute('DROP TABLE reading_marks');
        raw.execute('DROP TABLE reading_visits');
        raw.execute('DROP TABLE rule_templates');
        raw.execute('DROP TABLE chapter_undo');
        raw.execute('DROP TABLE chapter_undo_meta');
        raw.execute('PRAGMA user_version=10');
      } finally {
        raw.close();
      }
      final snapshot = await snapshotBeforeUpgrade(path);
      expect(snapshot, isNotNull);
      final previous = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
      expect(previous.select('PRAGMA user_version').single.values.single, 10);
      expect(
        previous.select('SELECT body FROM quotes').single['body'],
        text.substring(0, 9),
      );
      expect(
        previous.select(
          "SELECT name FROM sqlite_master WHERE name='reading_marks'",
        ),
        isEmpty,
      );
      previous.close();
      fileStore = ReaderStore(File(path));
      final migrated = (await fileStore.readingMarks(id)).single;
      expect(migrated.kind, 'highlight');
      expect(migrated.created, isEmpty);
      await fileStore.editReadingMark(
        id,
        migrated.id,
        label: '旧划线',
        note: '新增附注',
      );
      await fileStore.addReadingMark(
        migrated.source,
        kind: 'bookmark',
        label: '归来',
      );
      final service = LibraryBackup(fileStore, root, root);
      final archive = await service.create(
        Directory(p.join(root.path, 'export')),
      );
      final preview = await service.inspect(archive);
      expect(preview.metadata['schema'], readerSchemaVersion);
      restored = ReaderStore(File(p.join(preview.directory, 'reader.sqlite')));
      final marks = await restored.readingMarks(id);
      expect(marks.length, 2);
      expect(marks.last.note, '新增附注');
      expect(marks.first.label, '归来');
      expect((await restored.quotes(id)).single.text, text.substring(0, 9));
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
      await ShelfRepository(
        restored,
        Directory(preview.directory),
      ).trash(id, true);
      await ShelfRepository(restored, Directory(preview.directory)).purge(id);
      expect(await restored.readingMarks(id), isEmpty);
    } finally {
      await fileStore?.close();
      await restored?.close();
      await root.delete(recursive: true);
    }
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'mark management folds protected labels, notes and excerpts at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final source = await store.selection(book, 0, 9);
          await store.addReadingMark(
            source,
            kind: 'note',
            label: '未读名称机密',
            note: '未读想法机密',
          );
          final id = await store.addReadingMark(source, kind: 'bookmark');
          SourceSelection? opened;
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: ReadingMarksPage(
                store: store,
                bookId: book,
                canDisplay: (_) async => false,
                onSource: (value) => opened = value,
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('未读名称机密'), findsNothing);
          expect(find.text('未读想法机密'), findsNothing);
          expect(find.text(source.text), findsNothing);
          expect(find.text('主动查看这条阅读标记'), findsNWidgets(2));
          await tester.tap(find.text('主动查看这条阅读标记').first);
          await tester.pumpAndSettle();
          await tester.tap(find.text('回到原文').first);
          expect(opened?.text, source.text);
          expect((await store.readRanges(book, 0, text.length)), isEmpty);
          await tester.tap(find.byTooltip('删除标记').first);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, '删除'));
          await tester.pumpAndSettle();
          expect(
            (await store.readingMarks(book)).map((m) => m.id),
            isNot(contains(id)),
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
