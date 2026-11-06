import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

Future<File> _headerCopy(
  File source,
  File target,
  void Function(Map<String, dynamic>) change,
) async {
  final input = await source.open();
  final magic = await input.read(8), prefix = await input.read(4);
  final length = ByteData.sublistView(prefix).getUint32(0, Endian.little);
  final metadata =
      jsonDecode(utf8.decode(await input.read(length))) as Map<String, dynamic>;
  await input.close();
  change(metadata);
  final encoded = utf8.encode(jsonEncode(metadata));
  final next = ByteData(4)..setUint32(0, encoded.length, Endian.little);
  final output = target.openWrite();
  output.add(magic);
  output.add(next.buffer.asUint8List());
  output.add(encoded);
  await output.addStream(source.openRead(12 + length));
  await output.close();
  return target;
}

void main() {
  late Directory root;
  late ReaderStore store;
  late LibraryBackup backup;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-backup-counts-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    backup = LibraryBackup(store, root, root);
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Future<int> book(String text) async {
    final file = File(
      '${root.path}/originals/${DateTime.now().microsecondsSinceEpoch}.txt',
    );
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
    final id = await store.addBook('版本书', file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      '版本书.txt',
      'txt',
      SourceFingerprint(
        sha256.convert(utf8.encode(text)).toString(),
        utf8.encode(text).length,
      ),
    );
    return id;
  }

  Future<(int, int)> versions() async {
    final old = await book('旧版本。'), next = await book('新增序言。旧版本。');
    await store.publishSourceVersion(await store.sourceUpdateTarget(old), next);
    return (old, next);
  }

  test(
    'restore preview distinguishes logical books from physical source versions',
    () async {
      await versions();
      await book('独立另一书');
      final archive = await backup.create(Directory('${root.path}/backup'));
      final preview = await backup.inspect(archive);
      expect(preview.books, 3);
      expect(preview.sourceVersions, 3);
      expect(preview.logicalBooks, 2);
      expect(preview.metadata['logicalBooks'], 2);
      expect((await store.books()).length, 3);
    },
  );
  test('schema28 archives without the newer display field compute counts from verified version relationships', () async {
    final ids = await versions();
    final archive = await backup.create(Directory('${root.path}/backup'));
    final older = await _headerCopy(
      archive,
      File('${root.path}/older.bandu'),
      (m) => m.remove('logicalBooks'),
    );
    final preview = await backup.inspect(older);
    expect(preview.logicalBooks, 1);
    expect(preview.sourceVersions, 2);
    expect((await store.bookVersion(ids.$1)).currentBookId, ids.$2);
  });
  for (final value in [0, 3, '1']) {
    test(
      'mismatched or invalid logical count $value cannot activate a restore',
      () async {
        await versions();
        final archive = await backup.create(Directory('${root.path}/backup'));
        final invalid = await _headerCopy(
          archive,
          File('${root.path}/invalid.bandu'),
          (m) => m['logicalBooks'] = value,
        );
        await expectLater(backup.inspect(invalid), throwsFormatException);
        expect((await store.books()).length, 2);
        expect(
          await Directory('${root.path}/library-activations').exists(),
          false,
        );
      },
    );
  }
  test(
    'old preview objects still treat unversioned source rows as separate books',
    () {
      const preview = BackupPreview('', {'books': 7, 'ideas': 2}, 0);
      expect(preview.logicalBooks, 7);
      expect(preview.sourceVersions, 7);
      expect(preview.books, 7);
    },
  );
}
