import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/local_font.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/local_font_loader.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Uint8List font;
  setUpAll(() async {
    font = await File('assets/fonts/BanduReportSC-Regular.ttf').readAsBytes();
  });

  test('SFNT validation accepts the licensed fixture and rejects bad tables and unsupported containers', () {
    validateLocalFont(font);
    for (final signature in [0x74746366, 0x774f4646, 0x774f4632, 0]) {
      final changed = Uint8List.fromList(font);
      ByteData.sublistView(changed).setUint32(0, signature);
      expect(() => validateLocalFont(changed), throwsFormatException);
    }
    final changed = Uint8List.fromList(font),
        data = ByteData.sublistView(Uint8List.fromList(font));
    ByteData.sublistView(changed).setUint32(20, 0xffffffff);
    expect(() => validateLocalFont(changed), throwsFormatException);
    final duplicate = Uint8List.fromList(font);
    ByteData.sublistView(duplicate).setUint32(28, data.getUint32(12));
    expect(() => validateLocalFont(duplicate), throwsFormatException);
    expect(() => validateLocalFont(Uint8List(12)), throwsFormatException);
  });

  test(
    'content-addressed imports deduplicate without changing source or quotes',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(store.close);
      final book = await store.addBook('字体书', '/fixture.txt');
      const text = '银狐停在石桥旁。';
      await store.addBlocks(book, [const TextBlock(0, 0, text)]);
      await store.saveQuote(await store.selection(book, 0, 2));
      final first = await store.importLocalFont('自选字体.ttf', font),
          second = await store.importLocalFont('另一名称.ttf', font);
      expect(second.id, first.id);
      expect((await store.localFonts()).length, 1);
      expect(await store.localFontBytes(first.id), font);
      expect((await store.selection(book, 0, text.length)).text, text);
      expect((await store.quotes(book)).single.text, '银狐');
      expect((await store.usageTotals()).attempts, 0);
      final options = ReadingOptions(font: first.id);
      expect(ReadingOptions.decode(jsonEncode(options.toJson())), options);
      expect(options.family, localFontFamily(first.id));
      expect(
        () => ReadingOptions(font: 'local:bad').validate(),
        throwsArgumentError,
      );
    },
  );

  test('fonts referenced by books or templates cannot be removed', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final shelf = ShelfRepository(store, Directory('D:/unused-font-root'));
    final book = await store.addBook('字体引用', '/fixture.txt');
    final entry = await store.importLocalFont('引用.ttf', font);
    await shelf.saveReading(book, ReadingOptions(font: entry.id));
    await expectLater(store.removeLocalFont(entry.id), throwsStateError);
    await shelf.saveReading(book, const ReadingOptions());
    await store.customStatement('INSERT INTO companion_templates VALUES(?,?)', [
      '字体模板',
      jsonEncode({
        'reading': {'font': entry.id},
      }),
    ]);
    await expectLater(store.removeLocalFont(entry.id), throwsStateError);
    await store.customStatement('DELETE FROM companion_templates');
    await store.removeLocalFont(entry.id);
    expect(await store.localFonts(), isEmpty);
  });

  test(
    'simultaneous and repeated loads share a single engine registration',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(store.close);
      final entry = await store.importLocalFont('并发.ttf', font);
      var calls = 0;
      final session = LocalFontSession(
        register: (family, bytes) async {
          expect(family, localFontFamily(entry.id));
          expect(bytes.length, font.length);
          calls++;
        },
      );
      await Future.wait(
        List.generate(4, (_) => session.ensure(store, entry.id)),
      );
      await session.ensure(store, entry.id);
      expect(calls, 1);
      expect(session.admittedBytes, font.length);
    },
  );

  test('session admission is bounded and failed native loads are not retried silently', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final entry = await store.importLocalFont('有界.ttf', font);
    var calls = 0;
    final small = LocalFontSession(
      limit: font.length - 1,
      register: (_, _) async {
        calls++;
      },
    );
    await expectLater(small.ensure(store, entry.id), throwsStateError);
    expect(calls, 0);
    expect(small.admittedBytes, 0);
    final failed = LocalFontSession(
      register: (_, _) async {
        calls++;
        throw StateError('synthetic registration failure');
      },
    );
    await expectLater(failed.ensure(store, entry.id), throwsStateError);
    await expectLater(failed.ensure(store, entry.id), throwsStateError);
    expect(calls, 1);
    expect(failed.admittedBytes, font.length);
  });

  test(
    'metadata limit rejects additional fonts before writing a new blob',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(store.close);
      for (var i = 0; i < 128; i++) {
        await store.customStatement('INSERT INTO local_fonts VALUES(?,?,?)', [
          'reserved-$i',
          '元数据$i',
          Uint8List(1),
        ]);
      }
      await expectLater(
        store.importLocalFont('超额.ttf', font),
        throwsStateError,
      );
      expect((await store.localFonts()).length, 128);
    },
  );

  test(
    'different fonts share a cumulative budget and system choices consume none',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      addTearDown(store.close);
      final first = await store.importLocalFont('第一字体.ttf', font);
      // The second font only exercises structural validation and a mock registrar.
      final changed = Uint8List.fromList(font);
      changed[changed.length - 1] ^= 1;
      final second = await store.importLocalFont('第二字体.ttf', changed);
      var calls = 0;
      final session = LocalFontSession(
        limit: font.length * 2 - 1,
        register: (_, _) async {
          calls++;
        },
      );
      await session.ensure(store, 'sans');
      expect(session.admittedBytes, 0);
      await session.ensure(store, first.id);
      await expectLater(session.ensure(store, second.id), throwsStateError);
      await session.ensure(store, first.id);
      expect(calls, 1);
      expect(session.admittedBytes, font.length);
    },
  );

  test('complete backup restores local font bytes and per-book selection with no external font path', () async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    final root = await parent.createTemp('font-backup-v040-');
    final original = File('${root.path}/originals/source.txt');
    await original.parent.create(recursive: true);
    await original.writeAsString('银狐等候。');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    ReaderStore? restored;
    try {
      final book = await store.addBook('字体备份', original.path);
      await store.addBlocks(book, [const TextBlock(0, 0, '银狐等候。')]);
      await store.setState(book, 'ready');
      final entry = await store.importLocalFont('可携带.ttf', font);
      await ShelfRepository(
        store,
        root,
      ).saveReading(book, ReadingOptions(font: entry.id));
      final service = LibraryBackup(store, root, root);
      final archive = await service.create(Directory('${root.path}/backup'));
      final preview = await service.inspect(archive);
      expect(preview.metadata['schema'], readerSchemaVersion);
      restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      expect((await restored.localFonts()).single.id, entry.id);
      expect(await restored.localFontBytes(entry.id), font);
      expect(
        (await ShelfRepository(
          restored,
          Directory(preview.directory),
        ).reading(book)).font,
        entry.id,
      );
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored?.close();
      await store.close();
      if (!root.path
          .replaceAll('\\', '/')
          .contains('/temp/bandu/font-backup-v040-')) {
        throw StateError('Unexpected test root');
      }
      await root.delete(recursive: true);
    }
  });
}
