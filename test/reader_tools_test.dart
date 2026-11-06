import 'package:bandu_reader/data/schema_version.dart';

import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/core/chapter_pattern.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _text = '前言\n第一章 石桥\n银狐守在桥边。\n第二章 林间\n林舟沿小路归来。';
void main() {
  late ReaderStore store;
  late int book, other;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('规则工具', '/one.txt');
    other = await store.addBook('另一本', '/two.txt');
    for (final id in [book, other]) {
      await store.addBlocks(id, [TextBlock(0, 0, '文' * 20000)]);
      await store.setState(id, 'ready');
    }
  });
  tearDown(() => store.close());
  Future<BookEntry> entry(int id) async =>
      (await store.books()).firstWhere((b) => b.id == id);

  test('typed shared templates page by name, clone book rules and replace only after explicit flag', () async {
    final config = <String, dynamic>{
      'rules': [const TextFilterRule('广告').toJson()],
    };
    for (var i = 0; i < 45; i++) {
      await store.saveRuleTemplate(
        'filters',
        '规则${i.toString().padLeft(2, '0')}',
        config,
      );
    }
    final a = await store.ruleTemplates('filters');
    final b = await store.ruleTemplates('filters', after: a.last.name);
    final c = await store.ruleTemplates('filters', after: b.last.name);
    expect([a.length, b.length, c.length], [20, 20, 5]);
    expect(
      {
        ...a.map((t) => t.name),
        ...b.map((t) => t.name),
        ...c.map((t) => t.name),
      }.length,
      45,
    );
    await store.saveTextFilters(book, a.first.filters);
    await expectLater(
      store.saveRuleTemplate('filters', a.first.name, {'rules': []}),
      throwsStateError,
    );
    await store.saveRuleTemplate('filters', a.first.name, {
      'rules': [],
    }, replace: true);
    expect((await store.filterPolicy(book)).rules.single.text, '广告');
    await store.saveRuleTemplate(
      'chapters',
      a.first.name,
      const ChapterRulePreferences(segmentUnits: 5000).toJson(),
    );
    expect(
      (await store.ruleTemplates('chapters')).single.chapters.segmentUnits,
      5000,
    );
    await store.deleteRuleTemplate('filters', a.first.name);
    expect(await store.hasRuleTemplate('chapters', a.first.name), true);
    expect((await store.filterPolicy(book)).rules.single.text, '广告');
    await expectLater(
      store.saveRuleTemplate('unknown', '规则', {}),
      throwsArgumentError,
    );
    await expectLater(
      store.saveRuleTemplate('filters', '坏\n名字', config),
      throwsArgumentError,
    );
  });

  test('session updates stay bounded; history has keyset pages and never grants read scope', () async {
    await store.recordReadingVisit(book, 'same-session', 0);
    final created = (await store.readingVisits(bookId: book)).single.created;
    for (var i = 1; i < 100; i++) {
      await store.recordReadingVisit(book, 'same-session', i);
    }
    expect((await store.readingVisits(bookId: book)).single.position, 99);
    expect((await store.readingVisits(bookId: book)).single.created, created);
    await expectLater(
      store.recordReadingVisit(other, 'same-session', 2),
      throwsStateError,
    );
    await expectLater(
      store.recordReadingVisit(book, 'bad-offset', 20000),
      throwsArgumentError,
    );
    for (var i = 0; i < 44; i++) {
      await store.recordReadingVisit(book, 'jump-$i', i * 100);
    }
    final a = await store.readingVisits(bookId: book);
    final b = await store.readingVisits(bookId: book, before: a.last.id);
    final c = await store.readingVisits(bookId: book, before: b.last.id);
    expect([a.length, b.length, c.length], [20, 20, 5]);
    expect((await store.readStatistics(book)).units, 0);
    await store.saveReadingState(book, const ReadingState(offset: 4300));
    await store.markRead(book, [const SourceRange(0, 5)]);
    await store.clearReadingVisits(book);
    expect(await store.readingVisits(bookId: book), isEmpty);
    expect((await store.readingState(book)).offset, 4300);
    expect((await store.readStatistics(book)).units, 5);
    await store.recordReadingVisit(other, 'other-session', 5);
    final shelf = ShelfRepository(store, Directory.systemTemp);
    await shelf.trash(other, true);
    expect(await store.readingVisits(), isEmpty);
    await shelf.trash(other, false);
    expect((await store.readingVisits()).single.bookId, other);
    await shelf.trash(other, true);
    await shelf.purge(other);
    expect(await store.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect(await store.readingVisits(), isEmpty);
  });

  test('undo restores one complete directory and position identity while preserving source, notes and reads', () async {
    final id = await store.addBook('撤销目录', '/chapters.txt');
    await store.addBlocks(id, [const TextBlock(0, 0, _text)]);
    await store.setState(id, 'ready');
    final source = await entry(id);
    await store.ensureTextChapters(source);
    final old = await store.chapters(id);
    expect(await store.hasChapterUndo(id), false);
    final quote = await store.selection(id, 0, 2);
    await store.saveQuote(quote);
    await store.addReadingMark(quote, kind: 'note', note: '原始笔记');
    await store.markRead(id, [const SourceRange(0, 2)]);
    await store.saveReadingState(
      id,
      ReadingState(
        offset: _text.indexOf('林舟'),
        fontSize: 24,
        chapterOrdinal: 2,
      ),
    );
    await store.applyChapterPreview(
      ChapterPreview(source, 'manual', false, [
        ChapterEntry('合并章节', '', 0, source.units),
      ]),
    );
    expect((await store.chapters(id)).single.title, '合并章节');
    expect(await store.hasChapterUndo(id), true);
    await expectLater(
      store.applyChapterPreview(
        ChapterPreview(source, 'bad', false, [
          ChapterEntry('缺口', '', 1, source.units),
        ]),
      ),
      throwsStateError,
    );
    expect(await store.undoChapterPreview(source), true);
    expect(
      (await store.chapters(id)).map((e) => e.title),
      old.map((e) => e.title),
    );
    expect((await store.readingState(id)).chapterOrdinal, 2);
    expect((await store.readingState(id)).fontSize, 24);
    expect((await store.readingMarks(id, kind: 'note')).single.note, '原始笔记');
    expect((await store.quotes(id)).single.text, quote.text);
    expect((await store.readStatistics(id)).units, 2);
    expect(await store.undoChapterPreview(source), false);
    await store.applyChapterPreview(
      ChapterPreview(source, 'manual', false, [
        ChapterEntry('重划', '', 0, source.units),
      ]),
    );
    await store.addBlocks(id, [TextBlock(1, source.units, '追加原文')]);
    await expectLater(store.undoChapterPreview(source), throwsStateError);
    expect((await store.chapters(id)).single.title, '重划');
  });

  test('schema 11 migration and full backup restore retain typed templates, visits, marks and usable undo source binding', () async {
    final root = await Directory.systemTemp.createTemp('bandu-tools-upgrade-');
    ReaderStore? current, restored;
    try {
      final original = File(p.join(root.path, 'originals', '1.txt'));
      await original.parent.create(recursive: true);
      await original.writeAsString(_text);
      final path = p.join(root.path, 'reader.sqlite');
      current = ReaderStore(File(path));
      final id = await current.addBook('旧书', original.path);
      await current.addBlocks(id, [const TextBlock(0, 0, _text)]);
      await current.setState(id, 'ready');
      await current.addReadingMark(
        await current.selection(id, 0, 2),
        kind: 'note',
        note: '升级前笔记',
      );
      await current.close();
      current = null;
      final raw = sqlite3.open(path);
      try {
        removeFutureFixtureTables(raw, 11);
        for (final table in [
          'reading_visits',
          'rule_templates',
          'chapter_undo',
          'chapter_undo_meta',
        ]) {
          raw.execute('DROP TABLE $table');
        }
        raw.execute('PRAGMA user_version=11');
      } finally {
        raw.close();
      }
      final snapshot = await snapshotBeforeUpgrade(path);
      expect(snapshot, isNotNull);
      final previous = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
      expect(previous.select('PRAGMA user_version').single.values.single, 11);
      previous.close();
      current = ReaderStore(File(path));
      expect((await current.readingMarks(id)).single.note, '升级前笔记');
      final b = (await current.books()).single;
      await current.ensureTextChapters(b);
      await current.applyChapterPreview(
        ChapterPreview(b, 'manual', false, [
          ChapterEntry('合并', '', 0, b.units),
        ]),
      );
      await current.saveRuleTemplate('filters', '通用广告', {
        'rules': [const TextFilterRule('广告').toJson()],
      });
      await current.saveRuleTemplate(
        'chapters',
        '标题模式',
        const ChapterRulePreferences(segmentUnits: 6000).toJson(),
      );
      await current.recordReadingVisit(id, 'saved-session', 10);
      final backup = LibraryBackup(current, root, root);
      final archive = await backup.create(
        Directory(p.join(root.path, 'backup')),
      );
      final preview = await backup.inspect(archive);
      expect(preview.metadata['schema'], readerSchemaVersion);
      restored = ReaderStore(File(p.join(preview.directory, 'reader.sqlite')));
      final moved = (await restored.books()).single;
      expect(moved.path, isNot(b.path));
      expect(
        (await restored.ruleTemplates('filters')).single.filters.single.text,
        '广告',
      );
      expect(
        (await restored.ruleTemplates('chapters')).single.chapters.segmentUnits,
        6000,
      );
      expect((await restored.readingVisits()).single.position, 10);
      expect((await restored.readingMarks(id)).single.note, '升级前笔记');
      expect(await restored.undoChapterPreview(moved), true);
      expect((await restored.chapters(id)).map((e) => e.title), [
        '前言',
        '第一章 石桥',
        '第二章 林间',
      ]);
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await current?.close();
      await restored?.close();
      await root.delete(recursive: true);
    }
  });

  test('future schema is rejected before version metadata or records can be downgraded', () async {
    final root = await Directory.systemTemp.createTemp('bandu-schema-future-');
    ReaderStore? future;
    try {
      final path = p.join(root.path, 'reader.sqlite');
      final seed = ReaderStore(File(path));
      await seed.addBook('未来保留', '/future.txt');
      await seed.close();
      final raw = sqlite3.open(path);
      final futureVersion = seed.schemaVersion + 1;
      raw.execute('PRAGMA user_version=$futureVersion');
      raw.close();
      await expectLater(snapshotBeforeUpgrade(path), throwsStateError);
      future = ReaderStore(File(path));
      await expectLater(
        future.books(),
        throwsA(
          predicate<Object>((error) => error.toString().contains('此书库由更新版本创建')),
        ),
      );
      await future.close();
      future = null;
      final checked = sqlite3.open(path, mode: OpenMode.readOnly);
      expect(
        checked.select('PRAGMA user_version').single.values.single,
        futureVersion,
      );
      expect(checked.select('SELECT title FROM books').single['title'], '未来保留');
      checked.close();
    } finally {
      await future?.close();
      await root.delete(recursive: true);
    }
  });
}
