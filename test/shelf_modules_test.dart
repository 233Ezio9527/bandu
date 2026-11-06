import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'helpers/legacy_schema.dart';

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/cover_image.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late ReaderStore store;
  late ShelfRepository shelf;
  late int book;
  late File original;
  const text = '银狐守着石桥。林舟留下自己的猜测。';
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-modules-');
    original = File(p.join(root.path, 'originals', '100.txt'));
    await original.parent.create(recursive: true);
    await original.writeAsString(text);
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    shelf = ShelfRepository(store, root);
    book = await store.addBook('银狐100%_!', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });

  test('shelf literal search, groups, multiple tags, rename preserve canonical identity and quotes', () async {
    await store.saveQuote(await store.selection(book, 0, 7));
    for (var i = 0; i < 106; i++) {
      await store.addBook('书$i', 'unused$i.txt');
    }
    expect((await shelf.page()).books.length, 24);
    expect((await shelf.page(page: 4)).books.length, 11);
    expect((await shelf.page(query: '%_!')).books.single.book.id, book);
    await shelf.edit(book, title: '改名之后', group: '*', tags: ['种族', '伏笔', '种族']);
    final item = (await shelf.byId(book))!;
    expect(item.tags, ['种族', '伏笔']);
    expect(
      (await shelf.page(group: '*', tag: '种族')).books.single.book.id,
      book,
    );
    await shelf.saveGroup('世界观', previous: '*');
    expect((await shelf.byId(book))!.group, '世界观');
    await shelf.deleteGroup('世界观');
    expect((await shelf.page(group: '', tag: '伏笔')).books.single.book.id, book);
    expect((await store.selection(book, 0, text.length)).text, text);
    expect((await store.quotes(book)).single.text, '银狐守着石桥。');
  });

  test(
    'drag ordering is global and rebases dense ranks without losing metadata',
    () async {
      final a = await store.addBook('甲', 'a.txt'),
          b = await store.addBook('乙', 'b.txt');
      await shelf.edit(book, title: '银狐', group: '小说', tags: ['保留']);
      await shelf.move(book, b);
      expect((await shelf.page()).books.map((b) => b.book.id), [book, b, a]);
      await shelf.move(book, a, after: true);
      expect((await shelf.page()).books.map((b) => b.book.id), [b, a, book]);
      // Repeated insertion in one gap exercises the finite-precision rebalance.
      for (var i = 0; i < 70; i++) {
        await shelf.move(book, b);
        await shelf.move(a, b);
      }
      expect((await shelf.page()).books.map((b) => b.book.id).toSet(), {
        book,
        a,
        b,
      });
      expect((await shelf.byId(book))!.group, '小说');
      expect((await shelf.byId(book))!.tags, ['保留']);
      await expectLater(shelf.move(999, b), throwsStateError);
    },
  );

  test('recycle preserves references; manual purge clears related branches and FTS while protecting other books and shared APIs', () async {
    const profile = ApiProfile(
      id: 'shared',
      name: '共享',
      baseUrl: 'https://example.com',
      model: 'test',
      isDefault: true,
    );
    final ai = AiRepository(store), ideas = IdeaRepository(store);
    await ai.saveProfile(profile);
    final otherFile = File(p.join(root.path, 'originals', 'other.txt'));
    await otherFile.writeAsString('另一本书');
    final other = await store.addBook('另一书', otherFile.path);
    await store.addBlocks(other, [const TextBlock(0, 0, '另一本书')]);
    final source = await store.selection(book, 0, 7);
    await store.markRead(book, [const SourceRange(0, 7)]);
    await store.markRead(other, [const SourceRange(0, 4)]);
    expect(
      (await store
              .customSelect(
                'SELECT count(*) n FROM recall_chunks WHERE book_id=?',
                variables: [Variable(book)],
              )
              .getSingle())
          .read<int>('n'),
      greaterThan(0),
    );
    await store.saveQuote(source);
    final first = await ai.create(source, profile, const CompanionSettings());
    final next = await ai.create(
      source,
      profile,
      const CompanionSettings(),
      parentId: first.id,
    );
    await store.customStatement(
      'UPDATE ai_explanations SET reply_to=?,topic_id=? WHERE id=?',
      [first.id, first.id, next.id],
    );
    await store.customStatement('INSERT INTO ai_drafts VALUES(?,?)', [
      first.id,
      '草稿',
    ]);
    final note = await ideas.add(
      book,
      '银狐可能有约定',
      ['种族'],
      explanationId: first.id,
      excerpt: '某种约定',
    );
    final run = await ideas.createRun(
      bookId: book,
      ideaId: note.id,
      kind: 'discussion',
      question: '讨论',
      snapshot: '{}',
      settings: '{}',
      model: 'test',
    );
    await ideas.createRun(
      bookId: book,
      ideaId: note.id,
      parentId: run.id,
      kind: 'discussion',
      question: '追问',
      snapshot: '{}',
      settings: '{}',
      model: 'test',
    );
    await ideas.add(other, '另一条想法', []);
    await ideas.saveDraft('new:$book:0', '未保存想法');
    await ideas.saveDraft('reply:${note.id}', '未保存追问');
    await ideas.saveDraft('summary:$book', '未保存总结问题');
    await ideas.saveDraft('reply:0', '旧版未归属书籍的草稿');
    await shelf.saveReading(
      book,
      const ReadingOptions(font: 'serif', lineHeight: 2.2),
    );
    await shelf.trash(book, true);
    expect((await shelf.page(trash: true)).books.single.book.id, book);
    expect((await store.books()).single.id, other);
    expect((await ideas.list()).single.bookId, other);
    expect((await ideas.byId(note.id))!.body, note.body);
    expect(await original.exists(), true);
    await shelf.trash(book, false);
    expect((await ideas.list()).length, 2);
    expect((await store.quotes(book)).single.text, source.text);
    await expectLater(shelf.purge(book), throwsStateError);
    await shelf.trash(book, true);
    await shelf.purge(book);
    expect(await shelf.byId(book), null);
    expect(await original.exists(), false);
    expect(await otherFile.readAsString(), '另一本书');
    expect(
      (await store
              .customSelect(
                'SELECT count(*) n FROM recall_chunks WHERE book_id=?',
                variables: [Variable(other)],
              )
              .getSingle())
          .read<int>('n'),
      greaterThan(0),
    );
    expect(
      await store
          .customSelect(
            "SELECT rowid FROM recall_fts WHERE recall_fts MATCH '银狐'",
          )
          .get(),
      isEmpty,
    );
    expect((await ideas.list()).single.bookId, other);
    expect((await ai.profiles()).single.id, 'shared');
    expect(
      (await store.customSelect('PRAGMA foreign_key_check').get()),
      isEmpty,
    );
    expect(await ideas.draft('new:$book:0'), '');
    expect(await ideas.draft('reply:${note.id}'), '');
    expect(await ideas.draft('summary:$book'), '');
    expect(await ideas.draft('reply:0'), '旧版未归属书籍的草稿');
  });

  test('template application and copying preserve destination API, strict access and recall; invalid targets roll back', () async {
    final ai = AiRepository(store),
        templates = CompanionTemplateRepository(AiRepository(store));
    final other = await store.addBook('目标书', 'other.txt');
    const target = CompanionSettings(
      profileId: 'target-api',
      strict: true,
      historicalRead: false,
      recall: false,
      prompt: '目标原偏好',
    );
    const preference = CompanionSettings(
      profileId: 'source-api',
      strict: false,
      historicalRead: true,
      prompt: '关注种族生态',
      intents: ['解读内容', '语言辅助'],
      tone: '客观讲解',
      length: '深入',
      extension: '深入讨论',
    );
    await ai.saveSettings(other, target);
    await templates.save('生态', preference);
    final template = (await templates.list())['生态']!;
    expect(template.profileId, null);
    expect(template.strict, true);
    expect(template.historicalRead, false);
    await templates.copyTo([other], preference);
    final copied = await ai.settings(other);
    expect(copied.profileId, 'target-api');
    expect(copied.strict, true);
    expect(copied.historicalRead, false);
    expect(copied.recall, false);
    expect(copied.prompt, '关注种族生态');
    expect(copied.tone, '客观讲解');
    await expectLater(
      templates.copyTo([other, 9999], const CompanionSettings(prompt: '不能提交')),
      throwsStateError,
    );
    expect((await ai.settings(other)).prompt, '关注种族生态');
    await shelf.trash(other, true);
    await expectLater(templates.copyTo([other], preference), throwsStateError);
    await templates.delete('生态');
    expect(await templates.list(), isEmpty);
  });

  test('cover processing stores a bounded bitmap; complete backup restores cover, trash, ordering, typography and templates', () async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xffb7d6c5), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(1000, 1800);
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();
    image.dispose();
    picture.dispose();
    await saveBookCover(shelf, book, bytes);
    final first = (await shelf.byId(book))!.cover;
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await File(p.join(root.path, 'covers', first)).readAsBytes(),
    );
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    expect(descriptor.width, lessThanOrEqualTo(320));
    expect(descriptor.height, lessThanOrEqualTo(480));
    descriptor.dispose();
    buffer.dispose();
    await saveBookCover(shelf, book, bytes);
    expect(await File(p.join(root.path, 'covers', first)).exists(), false);
    await shelf.edit(book, title: '带封面的银狐', group: '小说', tags: ['种族']);
    await shelf.saveReading(
      book,
      const ReadingOptions(
        font: 'serif',
        lineHeight: 2.2,
        paragraphGap: 1.2,
        margin: 32,
      ),
    );
    await CompanionTemplateRepository(AiRepository(store))
        .save('种族模板', const CompanionSettings(prompt: '种族生态'));
    await store.customStatement('INSERT INTO file_cleanup VALUES(?)', [
      'originals/1.txt',
    ]);
    await shelf.trash(book, true);
    final service = LibraryBackup(store, root, root);
    final preview = await service.inspect(
      await service.create(Directory(p.join(root.path, 'work'))),
    );
    expect(preview.metadata['schema'], readerSchemaVersion);
    expect(preview.metadata['covers'], 1);
    final restored = ReaderStore(
      File(p.join(preview.directory, 'reader.sqlite')),
    );
    try {
      final copied = ShelfRepository(restored, Directory(preview.directory));
      final item = (await copied.byId(book))!;
      expect(item.book.title, '带封面的银狐');
      expect(item.group, '小说');
      expect(item.tags, ['种族']);
      expect(item.trashed, true);
      expect(
        await File(p.join(preview.directory, 'covers', item.cover)).exists(),
        true,
      );
      expect((await copied.reading(book)).lineHeight, 2.2);
      expect(
        (await CompanionTemplateRepository(
          AiRepository(restored),
        ).list())['种族模板']!.prompt,
        '种族生态',
      );
      await copied.cleanup();
      expect(await File(item.book.path).readAsString(), text);
      expect(
        await restored.customSelect('SELECT * FROM file_cleanup').get(),
        isEmpty,
      );
    } finally {
      await restored.close();
    }
    await expectLater(
      saveBookCover(shelf, book, Uint8List(12 * 1024 * 1024 + 1)),
      throwsA(isA<FormatException>()),
    );
  });

  test('0.10 schema-9 backup imports, snapshots before upgrade, and preserves original text and ideas', () async {
    await IdeaRepository(store).add(book, '旧版点子', []);
    await store.saveQuote(await store.selection(book, 0, 7));
    await store.close();
    final path = p.join(root.path, 'reader.sqlite');
    final raw = sqlite3.open(path);
    try {
      removeFutureFixtureTables(raw, 9);
      raw.execute('PRAGMA journal_mode=DELETE');
      for (final table in [
        'book_library',
        'shelf_groups',
        'shelf_tags',
        'reading_options',
        'companion_templates',
        'file_cleanup',
      ]) {
        raw.execute('DROP TABLE $table');
      }
      raw.execute("UPDATE books SET path='originals/1.txt'");
      raw.execute('DROP TABLE reading_marks');
      raw.execute('DROP TABLE reading_visits');
      raw.execute('DROP TABLE rule_templates');
      raw.execute('DROP TABLE chapter_undo');
      raw.execute('DROP TABLE chapter_undo_meta');
      raw.execute('PRAGMA user_version=9');
    } finally {
      raw.close();
    }
    final archive = await legacyPackage(root, File(path), original);
    store = ReaderStore(File(p.join(root.path, 'current.sqlite')));
    final service = LibraryBackup(store, root, root);
    final preview = await service.inspect(archive);
    final restoredPath = p.join(preview.directory, 'reader.sqlite');
    final snapshot = await snapshotBeforeUpgrade(restoredPath);
    expect(snapshot, isNotNull);
    final previous = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
    expect(previous.select('PRAGMA user_version').single.values.single, 9);
    previous.close();
    final restored = ReaderStore(File(restoredPath));
    try {
      final book = (await restored.books()).single;
      expect(await File(book.path).readAsString(), text);
      expect((await restored.quotes(book.id)).single.text, '银狐守着石桥。');
      expect((await IdeaRepository(restored).list()).single.body, '旧版点子');
      expect(
        (await ShelfRepository(
          restored,
          Directory(preview.directory),
        ).reading(book.id)),
        const ReadingOptions(),
      );
      final version =
          (await restored.customSelect('PRAGMA user_version').getSingle())
              .data
              .values
              .single;
      expect(version, readerSchemaVersion);
    } finally {
      await restored.close();
    }
  });

  test('10k-book pages remain bounded and can reach beyond the original 100-book shelf', () async {
    await store.customStatement(
      '''WITH RECURSIVE ids(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM ids WHERE n<10000)
      INSERT INTO books(id,title,path,state,kind) SELECT n,'规模书'||n,'test-'||n||'.txt','ready','text' FROM ids''',
    );
    final last = await shelf.page(page: 416);
    expect(last.total, 10000);
    expect(last.books.length, 16);
    expect(last.books.last.book.id, 1);
    expect((await shelf.page(query: '规模书9999')).books.single.book.id, 9999);
    expect((await shelf.page(page: 1000)).books, isEmpty);
  });

  test('invalid typography and metadata never modify source; cleanup cannot delete active or outside files', () async {
    await expectLater(
      shelf.edit(book, title: '', group: '', tags: []),
      throwsArgumentError,
    );
    await expectLater(
      shelf.saveReading(book, const ReadingOptions(lineHeight: 10)),
      throwsArgumentError,
    );
    await shelf.saveReading(
      book,
      const ReadingOptions(font: 'serif', lineHeight: 2.2, margin: 32),
    );
    expect(
      await shelf.reading(book),
      const ReadingOptions(font: 'serif', lineHeight: 2.2, margin: 32),
    );
    await store.customStatement('INSERT INTO file_cleanup VALUES(?)', [
      'originals/100.txt',
    ]);
    await store.customStatement('INSERT INTO file_cleanup VALUES(?)', [
      '../outside.txt',
    ]);
    await shelf.cleanup();
    expect(await original.readAsString(), text);
    expect((await store.selection(book, 0, text.length)).text, text);
  });
  test('permanent deletion waits for outstanding image writes before removing database or source', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final guarded = ShelfRepository(
      store,
      root,
      beforePurge: () async {
        entered.complete();
        await release.future;
      },
    );
    await guarded.trash(book, true);
    final pending = guarded.purge(book);
    await entered.future;
    expect(await original.exists(), true);
    expect(await shelf.byId(book), isNotNull);
    release.complete();
    await pending;
    expect(await original.exists(), false);
    expect(await shelf.byId(book), null);
  });
}

Future<void> _header(IOSink sink, Map<String, Object?> header) async {
  final bytes = utf8.encode(jsonEncode(header));
  sink.add(
    (ByteData(
      4,
    )..setUint32(0, bytes.length, Endian.little)).buffer.asUint8List(),
  );
  sink.add(bytes);
}

Future<File> legacyPackage(Directory work, File database, File original) async {
  final output = File(p.join(work.path, 'legacy.bandu')),
      sink = File(p.join(work.path, 'legacy.bandu')).openWrite();
  sink.add(ascii.encode('BANDU01\n'));
  await _header(sink, {
    'format': 'bandu-library',
    'version': 1,
    'schema': 9,
    'created': '2026-10-16T00:00:00Z',
    'books': 1,
    'ideas': 1,
    'secrets': false,
  });
  for (final entry in {
    'reader.sqlite': database,
    'originals/1.txt': original,
  }.entries) {
    await _header(sink, {
      'name': entry.key,
      'length': await entry.value.length(),
      'sha256': '${await sha256.bind(entry.value.openRead()).first}',
    });
    await sink.addStream(entry.value.openRead());
  }
  await _header(sink, {'end': 2});
  await sink.flush();
  await sink.close();
  return output;
}
