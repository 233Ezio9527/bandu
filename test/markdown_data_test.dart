import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const text = '# 河岸\n\n银狐**等候**旅人。\n\n![插图](river.png)\n\n`**代码原样**`\n';
  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a/mkAAAAASUVORK5CYII=',
  );
  late Directory root, originals;
  late ReaderStore store;
  setUp(() async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    root = await parent.createTemp('md-data-v038-');
    originals = Directory('${root.path}/originals');
    await originals.create();
    store = ReaderStore.forTest(NativeDatabase.memory());
  });
  tearDown(() async {
    await store.close();
    if (!root.path
        .replaceAll('\\', '/')
        .contains('/temp/bandu/md-data-v038-')) {
      throw StateError('Unexpected test root');
    }
    await root.delete(recursive: true);
  });
  Future<BookEntry> add() async {
    final source = File('${originals.path}/source.md');
    await source.writeAsString(text);
    final id = await store.addBook('河岸', source.path);
    await store.addBlocks(id, [const TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    return (await store.books()).single;
  }

  test('presentation indexing preserves original source, old quotes and read permissions', () async {
    final book = await add(),
        hash = sha256.convert(utf8.encode(text)).toString();
    final a = text.indexOf('银狐'), b = text.indexOf('旅人') + 2;
    final old = await store.selection(book.id, a, b);
    await store.saveQuote(old);
    await File('${root.path}/river.png').writeAsBytes(png);
    await store.ensureMarkdownPresentation(book, resourceRoot: root);
    final window = await store.window(book.id, 0);
    expect(window.text, text);
    expect(window.maskedText, isNot(contains('**等候**')));
    expect(
      window.presentation.where((r) => r.image != null).single.image,
      'river.png',
    );
    expect(window.presentation.first.style.bold, isTrue);
    expect((await store.quotes(book.id)).single.text, old.text);
    expect((await store.selection(book.id, a, b)).text, old.text);
    expect(
      sha256.convert(await File(book.path).readAsBytes()).toString(),
      hash,
    );
    expect((await window.markdownResources!.load('river.png')).bytes, png);
    expect(
      (await store
              .customSelect('SELECT count(*) n FROM read_ranges')
              .getSingle())
          .read<int>('n'),
      0,
    );
    expect((await store.usageTotals()).attempts, 0);
    final again = await store.window(book.id, 0);
    await store.ensureMarkdownPresentation(book);
    expect((await store.window(book.id, 0)).maskedText, again.maskedText);
  });
  test('missing references can be replaced explicitly and invalid replacement retains the old image', () async {
    final book = await add();
    await store.ensureMarkdownPresentation(book);
    final access = (await store.window(book.id, 0)).markdownResources!;
    expect((await access.load('river.png')).notice, isNotEmpty);
    await access.replace('river.png', 'selected.png', Stream.value(png));
    final before = await access.load('river.png');
    expect(before.bytes, png);
    await expectLater(
      access.replace(
        'river.png',
        'bad.png',
        Stream.value(utf8.encode('<html>invalid image</html>')),
      ),
      throwsFormatException,
    );
    expect((await access.load('river.png')).sha256Hex, before.sha256Hex);
    await expectLater(
      access.replace('unreferenced.png', 'selected.png', Stream.value(png)),
      throwsStateError,
    );
    expect((await store.selection(book.id, 0, text.length)).text, text);
  });
  test('cancelled indexing leaves canonical data intact and can be restarted manually', () async {
    final book = await add();
    await expectLater(
      store.ensureMarkdownPresentation(book, cancelled: () => true),
      throwsA(isA<ImportCancelled>()),
    );
    expect(
      (await store
              .customSelect('SELECT count(*) n FROM markdown_format')
              .getSingle())
          .read<int>('n'),
      0,
    );
    expect((await store.selection(book.id, 0, text.length)).text, text);
    await store.ensureMarkdownPresentation(book);
    expect((await store.window(book.id, 0)).markdownResources, isNotNull);
  });
  test('import collects local images by value and backup restores them without the source directory', () async {
    await File('${root.path}/river.png').writeAsBytes(png);
    final result = await BookImportJob(
      store,
      originals,
    ).run('river.md', Stream.value(utf8.encode(text)), markdownDirectory: root);
    expect(result.status, BookImportStatus.imported, reason: result.error);
    final book = (await store.books()).single;
    await File('${root.path}/river.png').delete();
    expect(
      (await store.markdownAssetAccess(book.id).load('river.png')).bytes,
      png,
    );
    final backup = LibraryBackup(store, root, root),
        file = await backup.create(Directory('${root.path}/backup'));
    final preview = await backup.inspect(file);
    final restored = ReaderStore.forTest(
      NativeDatabase(File('${preview.directory}/reader.sqlite')),
    );
    try {
      expect(restored.schemaVersion, readerSchemaVersion);
      expect((await restored.selection(book.id, 0, text.length)).text, text);
      expect(
        (await restored.markdownAssetAccess(book.id).load('river.png')).bytes,
        png,
      );
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored.close();
    }
  });
}
