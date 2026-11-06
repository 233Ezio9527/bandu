import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/text_encoding.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final fixture = Directory('test/fixtures/encodings');
  final expected = (jsonDecode(
    File('${fixture.path}/expected.json').readAsStringSync(),
  ) as Map).cast<String, String>();
  late Directory temp;
  late ReaderStore store;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bandu-codecs-');
    store = ReaderStore.forTest(NativeDatabase.memory());
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  for (final encoding in TextEncoding.values) {
    test(
      '${encoding.name} preview and import match independent Python oracle, retaining bytes',
      () async {
        final source = File('${fixture.path}/${encoding.name}.txt');
        final preview = await previewTextEncoding(source);
        expect(preview.encoding, encoding);
        expect(preview.text, expected[encoding.name]);
        final library = Directory('${temp.path}/originals');
        final result = await BookImportJob(store, library).run(
          'book.txt',
          source.openRead(),
          chooseEncoding: (file, name) async =>
              (await previewTextEncoding(file)).encoding,
        );
        expect(result.status, BookImportStatus.imported);
        final book = (await store.books()).single;
        expect(
          (await store.selection(book.id, 0, book.units)).text,
          expected[encoding.name],
        );
        expect(await File(book.path).readAsBytes(), await source.readAsBytes());
        expect(
          (await store
                  .customSelect('SELECT config FROM reading_options')
                  .getSingle())
              .read<String>('config'),
          contains(encoding.name),
        );
      },
    );
    test(
      '${encoding.name} decoder preserves characters across every byte split',
      () async {
        final bytes = await File('${fixture.path}/${encoding.name}.txt')
            .readAsBytes();
        for (var i = 0; i <= bytes.length; i++) {
          final decoded = await Stream<List<int>>.fromIterable([
            bytes.sublist(0, i),
            bytes.sublist(i),
          ]).transform(decoderFor(encoding)).join();
          expect(
            decoded.startsWith('\uFEFF') ? decoded.substring(1) : decoded,
            expected[encoding.name],
            reason: 'split=$i',
          );
        }
      },
    );
  }

  for (final encoding in [TextEncoding.utf16le, TextEncoding.utf16be]) {
    test('${encoding.name} without BOM can be chosen explicitly', () async {
      final file = File('${fixture.path}/${encoding.name}-no-bom.txt');
      expect(
        (await previewTextEncoding(file, encoding: encoding)).text,
        expected['${encoding.name}-no-bom'],
      );
    });
  }
  test(
    'UTF-16 incomplete bytes and unpaired surrogates fail without replacement',
    () async {
      for (final bytes in <List<int>>[
        [0x41],
        [0, 0xd8],
        [0, 0xdc],
        [0, 0xd8, 0x41, 0],
      ]) {
        expect(
          () => decoderFor(TextEncoding.utf16le).convert(bytes),
          throwsFormatException,
        );
        await expectLater(
          Stream.fromIterable(bytes.map((b) => [b]))
              .transform(decoderFor(TextEncoding.utf16le))
              .join(),
          throwsFormatException,
        );
      }
    },
  );
  test('64 KiB preview accepts a truncated UTF-8 tail but full import validates it', () async {
    final file = File('${temp.path}/tail.txt');
    await file.writeAsBytes([
      ...List.filled(65535, 65),
      ...utf8.encode('👩🏽‍🚀'),
    ]);
    final preview = await previewTextEncoding(file);
    expect(preview.encoding, TextEncoding.utf8);
    expect(preview.text.length, 4096);
    final result = await BookImportJob(
      store,
      temp,
    ).run('tail.txt', file.openRead());
    expect(result.status, BookImportStatus.imported);
    final book = (await store.books()).single;
    expect((await store.selection(book.id, 65535, book.units)).text, '👩🏽‍🚀');
  });
  test('UTF-32 BOM is rejected rather than misidentified as UTF-16', () async {
    final file = File('${temp.path}/utf32.txt');
    await file.writeAsBytes([255, 254, 0, 0, 65, 0, 0, 0]);
    await expectLater(previewTextEncoding(file), throwsFormatException);
  });
  test('skipping before book creation removes the staged original', () async {
    final originals = Directory('${temp.path}/originals');
    final result = await BookImportJob(store, originals).run(
      'skip.md',
      Stream.value(utf8.encode('hello')),
      chooseEncoding: (_, _) async => null,
    );
    expect(result.status, BookImportStatus.skipped);
    expect(await store.books(), isEmpty);
    expect(await originals.list().toList(), isEmpty);
  });
  test(
    'cancellation closes an input stream that has stopped producing events',
    () async {
      final listening = Completer<void>(), cancelled = Completer<void>();
      final source = StreamController<List<int>>(
        onListen: () => listening.complete(),
        onCancel: () => cancelled.complete(),
      );
      final originals = Directory('${temp.path}/originals');
      final job = BookImportJob(store, originals);
      final result = job.run('waiting.txt', source.stream);
      await listening.future;
      job.cancel();
      expect(
        (await result.timeout(const Duration(seconds: 2))).status,
        BookImportStatus.paused,
      );
      expect(cancelled.isCompleted, isTrue);
      expect(await store.books(), isEmpty);
      expect(await originals.list().toList(), isEmpty);
      await source.close();
    },
  );
  test(
    'background cancellation during encoding selection cannot restart parsing',
    () async {
      final choosing = Completer<void>(), choice = Completer<TextEncoding?>();
      final job = BookImportJob(store, temp);
      final result = job.run(
        'pause.txt',
        Stream.value(utf8.encode('hello')),
        chooseEncoding: (_, _) {
          choosing.complete();
          return choice.future;
        },
      );
      await choosing.future;
      job.cancel();
      choice.complete(TextEncoding.utf8);
      expect((await result).status, BookImportStatus.paused);
      expect(await store.books(), isEmpty);
    },
  );
  test('malformed late text is failed; a subsequent independent import still succeeds', () async {
    final bad = await BookImportJob(
      store,
      temp,
    ).run('bad.txt', Stream.value([...List.filled(70000, 65), 255]));
    expect(bad.status, BookImportStatus.failed);
    expect((await store.books()).single.state, 'failed');
    final good = await BookImportJob(
      store,
      temp,
    ).run('good.md', Stream.value(utf8.encode('# 第一章\n正文')));
    expect(good.status, BookImportStatus.imported);
    expect((await store.books()).first.state, 'ready');
  });
  test('one job cannot run two producers concurrently', () async {
    final job = BookImportJob(store, temp);
    final result = job.run('once.txt', Stream.value([65]));
    await expectLater(
      job.run('twice.txt', Stream.value([66])),
      throwsStateError,
    );
    expect((await result).status, BookImportStatus.imported);
  });
  test(
    'producer cancellation retains a clearly paused partial book and original',
    () async {
      final job = BookImportJob(store, temp);
      final result = await job.run(
        'large.txt',
        Stream.value(utf8.encode('正文。\n' * 100000)),
        onProgress: (_) => job.cancel(),
      );
      expect(result.status, BookImportStatus.paused);
      final book = (await store.books()).single;
      expect(book.state, 'cancelled');
      expect(book.blocks, greaterThan(0));
      expect(book.units, lessThan(400000));
      expect(await File(book.path).exists(), isTrue);
    },
  );
}
