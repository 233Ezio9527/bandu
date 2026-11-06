import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/comic_folder_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/comic_folder_picker.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.bandu/comic_folder');
  const codec = StandardMethodCodec();
  late Directory root;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-comic-channel-');
    store = ReaderStore.forTest(NativeDatabase.memory());
  });
  tearDown(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await store.close();
    await root.delete(recursive: true);
  });
  test('Android folder selection uses a tree URI, progress token and private staged adoption', () async {
    final calls = <String>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      if (call.method == 'pick') {
        return {'uri': 'content://synthetic/tree/comic', 'name': '安卓图片'};
      }
      if (call.method == 'pack') {
        final args = call.arguments as Map;
        expect(args['uri'], 'content://synthetic/tree/comic');
        final destination = args['path'] as String;
        expect(destination.startsWith(root.path), true);
        expect(destination.endsWith('.cbz.partial'), true);
        await binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(
            MethodCall('progress', {
              'job': args['job'],
              'files': 3,
              'totalFiles': 3,
              'bytes': 99,
              'totalBytes': 99,
              'scanning': false,
            }),
          ),
          (_) {},
        );
        await File('test/fixtures/comics/natural.cbz').copy(destination);
        return null;
      }
      fail('Unexpected method ${call.method}');
    });
    final picker = ComicFolderPicker(android: true);
    final selection = (await picker.pick())!;
    expect(selection.directory, null);
    expect(selection.name, '安卓图片');
    final job = ComicFolderImportJob(
      store,
      Directory('${root.path}/originals'),
    );
    final progress = <int>[];
    final result = await job.run(
      selection.name,
      pack: (path, onProgress) => picker.run(job, selection, path, onProgress),
      onProgress: (value) => progress.add(value.files),
    );
    expect(result.status, BookImportStatus.imported, reason: result.error);
    expect(progress, [3]);
    expect(calls, ['pick', 'pack']);
    expect((await store.comicPages(result.bookId!, start: 0)).length, 3);
  });
  test('canceling Android picker creates no task and no archive', () async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'pick');
      return null;
    });
    expect(await ComicFolderPicker(android: true).pick(), null);
    expect(root.listSync(), isEmpty);
  });
}
