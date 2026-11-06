import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late ReaderStore store;
  late LibraryBackup service;
  late File archive;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-restore-reservation-');
    final original = File('${root.path}/originals/source.txt');
    await original.parent.create(recursive: true);
    await original.writeAsString('合成原书');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    await store.addBook('原书', original.path);
    service = LibraryBackup(store, root, root);
    archive = await service.create(Directory('${root.path}/work'));
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  test('concurrent inspections own unique fresh directories and preserve an existing folder', () async {
    final old = Directory('${root.path}/restored-libraries/restore-1');
    await old.create(recursive: true);
    final sentinel = File('${old.path}/keep');
    await sentinel.writeAsString('保留');
    final previews = await Future.wait([
      service.inspect(archive),
      service.inspect(archive),
    ]);
    try {
      expect(previews.map((e) => e.directory).toSet().length, 2);
      expect(previews.every((e) => e.directory != old.path), true);
      expect(await sentinel.readAsString(), '保留');
      expect((await activeLibrary(root)).path, root.path);
    } finally {
      for (final preview in previews) {
        preview.discardCredentials();
      }
    }
  });
  test('activation IDs stay monotonic after clock rollback and digit-length change', () async {
    final first = await service.inspect(archive);
    await service.activate(first);
    final markers = Directory('${root.path}/library-activations');
    await File('${markers.path}/999999999999999999.json')
        .writeAsString(jsonEncode({'library': p.basename(first.directory)}));
    expect((await activeLibrary(root)).path, first.directory);
    final second = await service.inspect(archive);
    await service.activate(second);
    expect(
      await File('${markers.path}/1000000000000000000.json').exists(),
      true,
    );
    expect((await activeLibrary(root)).path, second.directory);
    expect(await File('${first.directory}/reader.sqlite').exists(), true);
  });
  test('reusing the active prepared library is rejected before rewriting activation', () async {
    final preview = await service.inspect(archive);
    await service.activate(preview);
    final before = await Directory('${root.path}/library-activations')
        .list()
        .length;
    await expectLater(service.activate(preview), throwsFormatException);
    expect(
      await Directory('${root.path}/library-activations').list().length,
      before,
    );
    expect((await activeLibrary(root)).path, preview.directory);
  });
  test('concurrent activations publish different markers without replacing an older one', () async {
    final seed = await service.inspect(archive);
    await service.activate(seed);
    final markers = Directory('${root.path}/library-activations');
    final sentinel = File('${markers.path}/999999999999999999.json');
    final content = jsonEncode({'library': p.basename(seed.directory)});
    await sentinel.writeAsString(content);
    final previews = await Future.wait(
      List.generate(8, (_) => service.inspect(archive)),
    );
    await Future.wait(previews.map(service.activate));
    final published = await markers
        .list()
        .where((e) => e.path.endsWith('.json'))
        .toList();
    expect(published.length, 10);
    expect(await sentinel.readAsString(), content);
    final destinations = <String>{};
    for (final file in published.cast<File>()) {
      destinations.add(
        jsonDecode(await file.readAsString())['library'] as String,
      );
    }
    expect(destinations.length, 9);
    expect(
      previews.map((e) => p.basename(e.directory)).every(destinations.contains),
      true,
    );
    final active = await activeLibrary(root);
    expect(previews.any((e) => e.directory == active.path), true);
  });
}
