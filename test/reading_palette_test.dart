import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:path/path.dart' as p;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'full backup restores per-book palette and indentation with original bytes',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bandu-palette-backup-',
      );
      final store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
      ReaderStore? restored;
      try {
        const text = '旅人在河边查看地图。';
        final original = File(p.join(root.path, 'originals/book.txt'));
        await original.parent.create(recursive: true);
        await original.writeAsString(text);
        final book = await store.addBook('配色备份', original.path);
        await store.addBlocks(book, [const TextBlock(0, 0, text)]);
        await store.setState(book, 'ready');
        const options = ReadingOptions(
          font: 'serif',
          hideUnreadTitles: true,
          firstLineIndent: 2,
          foreground: 0xffdfe4e0,
          background: 0xff181c20,
        );
        await ShelfRepository(store, root).saveReading(book, options);
        final service = LibraryBackup(store, root, root);
        final preview = await service.inspect(
          await service.create(Directory(p.join(root.path, 'work'))),
        );
        final copy = restored = ReaderStore(
          File(p.join(preview.directory, 'reader.sqlite')),
        );
        final shelf = ShelfRepository(copy, Directory(preview.directory));
        expect(await shelf.reading(book), options);
        final restoredBook = (await copy.books()).single;
        expect(await File(restoredBook.path).readAsString(), text);
        expect((await copy.selection(book, 0, text.length)).text, text);
        await shelf.saveReading(book, const ReadingOptions());
        expect(await shelf.reading(book), const ReadingOptions());
      } finally {
        await restored?.close();
        await store.close();
        if (p.equals(
              root.absolute.parent.path,
              Directory.systemTemp.absolute.path,
            ) &&
            p.basename(root.path).startsWith('bandu-palette-backup-')) {
          await root.delete(recursive: true);
        }
      }
    },
  );
  test('old typography defaults preserve source indentation and colors', () {
    final old = const ReadingOptions().toJson()
      ..remove('firstLineIndent')
      ..remove('foreground')
      ..remove('background');
    final decoded = ReadingOptions.decode(jsonEncode(old));
    expect(decoded.firstLineIndent, -1);
    expect(decoded.foreground, isNull);
    expect(decoded.background, isNull);
    expect(decoded, const ReadingOptions());
  });
  test('color overrides must be opaque, paired and bounded', () {
    for (final invalid in [
      const ReadingOptions(firstLineIndent: 5),
      const ReadingOptions(firstLineIndent: -2),
      const ReadingOptions(foreground: 0xffffffff),
      const ReadingOptions(foreground: 0x80ffffff, background: 0xff000000),
      const ReadingOptions(foreground: 0xffffffff, background: 0x1ffffffff),
    ]) {
      expect(invalid.validate, throwsArgumentError);
    }
    const night = ReadingOptions(
      firstLineIndent: 3,
      foreground: 0xffdfe4e0,
      background: 0xff181c20,
    );
    night.validate();
    expect(ReadingOptions.decode(jsonEncode(night.toJson())), night);
  });
  test('reset clears old merged colors while preserving unrelated per-book options', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final shelf = ShelfRepository(store, Directory.systemTemp);
    try {
      final book = await store.addBook('本地配色', '/synthetic.txt');
      await store.customStatement('INSERT INTO reading_options VALUES(?,?)', [
        book,
        jsonEncode({'importEncoding': 'utf8', 'preserve-marker': 17}),
      ]);
      await shelf.saveReading(
        book,
        const ReadingOptions(
          hideUnreadTitles: true,
          firstLineIndent: 2,
          foreground: 0xffdfe4e0,
          background: 0xff181c20,
        ),
      );
      expect((await shelf.reading(book)).background, 0xff181c20);
      await shelf.saveReading(book, const ReadingOptions());
      expect(await shelf.reading(book), const ReadingOptions());
      final raw = jsonDecode(
        (await store
                .customSelect('SELECT config FROM reading_options')
                .getSingle())
            .read<String>('config'),
      ) as Map;
      expect(raw['foreground'], 0);
      expect(raw['background'], 0);
      expect(raw['importEncoding'], 'utf8');
      expect(raw['preserve-marker'], 17);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      await store.close();
    }
  });
}
