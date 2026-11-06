import 'dart:convert';
import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';

void main() {
  late Directory temp;
  late ReaderStore store;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bandu-test-');
    store = ReaderStore(File('${temp.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  test(
    'streaming ingest waits for writes, reopens and keyset-loads final blocks',
    () async {
      final source = '\uFEFF${'第一段。\n第二段😀\n\n' * 40000}';
      final file = File('${temp.path}/novel.txt');
      await file.writeAsBytes(utf8.encode(source));
      final id = await store.addBook('测试', file.path);
      var inFlight = 0;
      var batches = 0;
      final progress = await IngestJob().run(file.path, (blocks) async {
        expect(++inFlight, 1);
        expect(blocks.length, lessThanOrEqualTo(32));
        await Future<void>.delayed(const Duration(milliseconds: 1));
        await store.addBlocks(id, blocks);
        batches++;
        inFlight--;
      }, (_) {});
      expect(batches, greaterThan(1));
      expect(progress.units, source.length - 1);
      await store.setState(id, 'ready');
      await store.close();
      store = ReaderStore(File('${temp.path}/reader.sqlite'));
      final end = await store.window(id, progress.blocks - 4);
      expect(end.blocks.last.end, source.length - 1);
      expect(end.text, source.substring(end.start + 1));
      expect(end.blocks.length, 4);
      expect((await store.books()).single.state, 'ready');
    },
  );

  test(
    'saved cross-block quote survives reopen and source-based return',
    () async {
      final id = await store.addBook('来源测试', '/source.txt');
      await store.addBlocks(id, [
        const TextBlock(0, 0, '第一段。\n'),
        const TextBlock(1, 5, '第二段。\n'),
        const TextBlock(2, 10, '第三段。\n'),
      ]);
      final window = await store.window(id, 0);
      final quote = window.select(3, 12);
      await store.saveQuote(quote);
      await store.close();
      store = ReaderStore(File('${temp.path}/reader.sqlite'));
      final restored = (await store.quotes(id)).single;
      final returned = await store.windowAt(
        id,
        restored.start,
        endOffset: restored.end,
      );
      expect(returned.blocks.length, 2);
      expect(
        (await store.selection(id, restored.start, restored.end)).text,
        quote.text,
      );
    },
  );

  test(
    'schema 1 upgrades without losing books, original blocks or quotes',
    () async {
      await store.close();
      final file = File('${temp.path}/v1.sqlite');
      final old = sqlite3.open(file.path);
      old.execute('PRAGMA journal_mode=WAL');
      old.execute('PRAGMA wal_autocheckpoint=0');
      old.execute(
        'CREATE TABLE books(id INTEGER PRIMARY KEY,title TEXT,path TEXT,units INTEGER,blocks INTEGER,state TEXT,kind TEXT)',
      );
      old.execute(
        'CREATE TABLE blocks(book_id INTEGER,ordinal INTEGER,start INTEGER,body TEXT,PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID',
      );
      old.execute('CREATE INDEX block_source_offset ON blocks(book_id,start)');
      old.execute(
        'CREATE TABLE quotes(id INTEGER PRIMARY KEY,book_id INTEGER,start INTEGER,end INTEGER,body TEXT)',
      );
      old.execute(
        "INSERT INTO books VALUES(1,'旧书','/original.txt',5,1,'ready','text')",
      );
      old.execute("INSERT INTO blocks VALUES(1,0,0,'旧的正文。')");
      old.execute("INSERT INTO quotes VALUES(1,1,1,4,'的正文')");
      removeFutureFixtureTables(old, 1);
      old.execute('PRAGMA user_version=1');
      final snapshot = await snapshotBeforeUpgrade(file.path);
      expect(snapshot, isNotNull);
      final recovered = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
      expect(recovered.select('PRAGMA user_version').single.values.single, 1);
      expect(recovered.select('SELECT body FROM quotes').single['body'], '的正文');
      recovered.close();
      old.close();
      store = ReaderStore(file);
      expect((await store.books()).single.title, '旧书');
      expect((await store.quotes(1)).single.text, '的正文');
      expect((await store.window(1, 0)).text, '旧的正文。');
      expect((await store.readingState(1)).fontSize, 20);
      await store.saveReadingState(
        1,
        const ReadingState(offset: 2, fontSize: 24),
      );
      expect((await store.readingState(1)).offset, 2);
      expect((await store.readingState(1)).fontSize, 24);
      expect(await store.chapters(1), isEmpty);
      expect(await snapshotBeforeUpgrade(file.path), isNull);
    },
  );

  test('cross-window range reads exact canonical text in both directions and bounds allocation', () async {
    final id = await store.addBook('跨窗口', '/source.txt');
    final other = await store.addBook('另一本', '/other.txt');
    final text = '原文一二三四五六七八九十。\n' * 4000;
    final assembler = BlockAssembler();
    final blocks = [...assembler.add(text), ...assembler.finish()];
    await store.addBlocks(id, blocks);
    final forward = await store.selection(id, 8000, 22000);
    final reverse = await store.selection(id, 22000, 8000);
    expect(forward.text, text.substring(8000, 22000));
    expect(reverse.text, forward.text);
    expect(
      (await store.windowAt(
        id,
        forward.start,
        endOffset: forward.end,
      )).blocks.length,
      2,
    );
    await store.saveQuote(forward);
    await expectLater(store.selection(id, 0, 32769), throwsRangeError);
    await expectLater(store.selection(other, 0, 5), throwsRangeError);
    await expectLater(
      store.saveQuote(SourceSelection(id, 1, 4, '篡改内容')),
      throwsStateError,
    );
    await store.saveReadingState(
      id,
      const ReadingState(offset: 8000, fontSize: 26),
    );
    expect((await store.readingState(other)).offset, 0);
    expect((await store.readingState(other)).fontSize, 20);
  });

  test('cancel during first transaction commits only that batch', () async {
    final file = File('${temp.path}/large.txt');
    await file.writeAsString('正文没有换行' * 200000);
    final id = await store.addBook('取消测试', file.path);
    final job = IngestJob();
    var calls = 0;
    await expectLater(
      job.run(file.path, (blocks) async {
        calls++;
        await store.addBlocks(id, blocks);
        job.cancel();
      }, (_) {}),
      throwsA(isA<ImportCancelled>()),
    );
    expect(calls, 1);
    expect((await store.books()).single.blocks, 32);
  });

  test(
    'schema 3 snapshots and upgrades positions, font, source and quotes',
    () async {
      final id = await store.addBook('旧版0.3', '/old.txt');
      await store.addBlocks(id, [const TextBlock(0, 0, '原有正文不改写。')]);
      await store.saveQuote(await store.selection(id, 1, 5));
      await store.saveReadingState(
        id,
        const ReadingState(offset: 3, fontSize: 26),
      );
      await store.close();
      final path = '${temp.path}/reader.sqlite';
      final old = sqlite3.open(path);
      try {
        removeFutureFixtureTables(old, 3);
        old.execute('ALTER TABLE reading_state DROP COLUMN chapter_ordinal');
        old.execute('ALTER TABLE epub_runs DROP COLUMN document');
        old.execute('DROP INDEX IF EXISTS epub_image_offset');
        old.execute('DROP TABLE recall_fts');
        old.execute('DROP TABLE recall_chunks');
        old.execute('DROP TABLE recall_state');
        old.execute('DROP TABLE read_ranges');
        old.execute('DROP TABLE reading_extent');
        old.execute('DROP TABLE ai_drafts');
        old.execute('DROP TABLE ai_explanations');
        old.execute('DROP TABLE companion_settings');
        old.execute('DROP TABLE api_profiles');
        old.execute('DROP TABLE reading_marks');
        old.execute('DROP TABLE reading_visits');
        old.execute('DROP TABLE rule_templates');
        old.execute('DROP TABLE chapter_undo');
        old.execute('DROP TABLE chapter_undo_meta');
        old.execute('PRAGMA user_version=3');
      } finally {
        old.close();
      }
      final snapshot = await snapshotBeforeUpgrade(path);
      expect(snapshot, isNotNull);
      final backup = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
      expect(backup.select('PRAGMA user_version').single.values.single, 3);
      expect(
        backup.select('SELECT body FROM blocks').single['body'],
        '原有正文不改写。',
      );
      backup.close();
      store = ReaderStore(File(path));
      expect((await store.window(id, 0)).text, '原有正文不改写。');
      final state = await store.readingState(id);
      expect(state.offset, 3);
      expect(state.fontSize, 26);
      expect(state.chapterOrdinal, isNull);
      expect((await store.quotes(id)).single.text, '有正文不');
    },
  );

  test(
    'invalid UTF-8 is rejected instead of silently changing source text',
    () async {
      final file = File('${temp.path}/broken.txt');
      await file.writeAsBytes([0xff, 0xfe, 0x00]);
      await expectLater(
        IngestJob().run(file.path, (_) async {}, (_) {}),
        throwsFormatException,
      );
    },
  );
}
