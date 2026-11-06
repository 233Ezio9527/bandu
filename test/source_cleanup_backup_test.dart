import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/original_identity.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late LibraryBackup backup;
  late int old, current;
  late String oldPath, currentPath;
  late SourceFingerprint oldFingerprint, currentFingerprint;
  const oldText = '银狐在石桥边等候旅人。';
  const currentText = '新增序言。银狐在石桥边等候旅人。';

  SourceFingerprint fingerprint(String text) {
    final bytes = utf8.encode(text);
    return SourceFingerprint(sha256.convert(bytes).toString(), bytes.length);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'bandu-source-cleanup-backup-',
    );
    originals = await Directory(p.join(root.path, 'originals')).create();
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    backup = LibraryBackup(store, root, root);
    Future<int> seed(String name, String text) async {
      final file = await File(p.join(originals.path, '$name.txt'))
          .writeAsString(text);
      final id = await store.addBook(name, file.path);
      await store.addBlocks(id, [TextBlock(0, 0, text)]);
      await store.setState(id, 'ready');
      await store.saveOriginalFingerprint(
        id,
        '$name.txt',
        'txt',
        fingerprint(text),
      );
      return id;
    }

    old = await seed('old', oldText);
    current = await seed('current', currentText);
    oldPath = (await ShelfRepository(store, root).byId(old))!.book.path;
    currentPath = (await ShelfRepository(store, root).byId(current))!.book.path;
    oldFingerprint = fingerprint(oldText);
    currentFingerprint = fingerprint(currentText);
    final versions = SourceVersions(store, originals);
    await versions.publish(await versions.prepare(old), current);
    await store.markRead(old, [SourceRange(0, oldText.length)]);
    await store.saveReadingState(old, ReadingState(offset: oldText.length));
    await store.saveQuote(await store.selection(old, 0, 5));
    await store.saveQuote(await store.selection(current, 0, 5));
    await store.ensureRecallIndex(old);
  });

  tearDown(() async {
    await store.close();
    if (root.parent.absolute.path != Directory.systemTemp.absolute.path ||
        !p.basename(root.path).startsWith('bandu-source-cleanup-backup-')) {
      throw StateError('Unexpected source cleanup backup fixture');
    }
    await root.delete(recursive: true);
  });

  Directory work(String name) =>
      Directory(p.join(root.path, '.maintenance', name));

  Future<void> clearOld() async {
    final cleanup = SourceCleanup(store, root);
    final receipt = await cleanup.commit(await cleanup.inspect(old));
    expect(receipt.filesPending, false);
    expect(await File(oldPath).exists(), false);
  }

  test('a real pruned historical source round trips through full backup and inspection without activation or reference retargeting', () async {
    final note = await IdeaRepository(store).add(old, '保留旧版人物关系的想法', ['旧版']);
    await clearOld();
    final archive = await backup.create(work('roundtrip'));
    final preview = await backup.inspect(archive);
    expect(preview.sourceVersions, 2);
    expect(preview.logicalBooks, 1);
    expect(preview.includesCredentials, false);
    expect((await activeLibrary(root)).path, root.path);
    final restoredRoot = Directory(preview.directory);
    final restored = ReaderStore(
      File(p.join(restoredRoot.path, 'reader.sqlite')),
    );
    try {
      expect(await restored.sourceRemoved(old), true);
      expect(await restored.sourceRemoved(current), false);
      final keptOld = (await ShelfRepository(restored, restoredRoot).byId(old))!
          .book;
      final keptCurrent = (await ShelfRepository(
        restored,
        restoredRoot,
      ).byId(current))!.book;
      expect(keptOld.id, old);
      expect(keptOld.units, oldText.length);
      expect(keptOld.blocks, 1);
      expect(keptOld.path, p.join(restoredRoot.path, 'originals', '$old.txt'));
      expect(await File(keptOld.path).exists(), false);
      final restoredCurrentFile = File(keptCurrent.path);
      expect(await restoredCurrentFile.readAsString(), currentText);
      expect(
        await fingerprintLocalFile(restoredCurrentFile),
        currentFingerprint,
      );
      expect(
        (await restored.originalFingerprint(old))!.fingerprint,
        oldFingerprint,
      );
      expect(
        (await restored.originalFingerprint(current))!.fingerprint,
        currentFingerprint,
      );
      expect((await restored.bookVersion(old)).currentBookId, current);
      expect((await restored.bookVersion(old)).revision, 1);
      expect((await restored.bookVersion(current)).revision, 2);
      expect(
        (await restored.selection(current, 0, currentText.length)).text,
        currentText,
      );
      await expectLater(
        restored.selection(old, 0, oldText.length),
        throwsStateError,
      );
      expect(await restored.duplicateOriginal('txt', oldFingerprint), isNull);
      expect(
        await OriginalIdentity(
          restored,
          Directory(p.join(restoredRoot.path, 'originals')),
        ).verifiedDuplicate('txt', oldFingerprint),
        isNull,
      );
      final keptPoint = (await IdeaRepository(restored).byId(note.id))!;
      expect(keptPoint.bookId, old);
      expect(keptPoint.body, note.body);
      expect(keptPoint.tags, note.tags);
      expect((await restored.readingState(old)).offset, oldText.length);
      expect((await restored.readStatistics(old)).units, oldText.length);
      final oldQuotes = await restored
          .customSelect(
            'SELECT book_id,start,end FROM quotes WHERE book_id=?',
            variables: [Variable(old)],
          )
          .get();
      expect(oldQuotes, hasLength(1));
      expect(oldQuotes.single.read<int>('book_id'), old);
      expect(oldQuotes.single.read<int>('start'), 0);
      expect(oldQuotes.single.read<int>('end'), 5);
      expect(
        (await restored.quotes(current)).single.text,
        currentText.substring(0, 5),
      );
      expect(
        await restored
            .customSelect(
              'SELECT 1 FROM blocks WHERE book_id=?',
              variables: [Variable(old)],
            )
            .get(),
        isEmpty,
      );
      expect(
        await restored
            .customSelect(
              'SELECT 1 FROM recall_chunks WHERE book_id=?',
              variables: [Variable(old)],
            )
            .get(),
        isEmpty,
      );
      expect(
        await restored.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
      // Restored app-owned guards prevent a late index checkpoint from
      // restoring the intentionally absent canonical source.
      await expectLater(
        restored.addBlocks(old, [const TextBlock(0, 0, oldText)]),
        throwsA(isA<Exception>()),
      );
    } finally {
      await restored.close();
    }
    expect((await activeLibrary(root)).path, root.path);
    expect(await File(currentPath).readAsString(), currentText);
    expect(await store.sourceRemoved(old), true);
  });

  test(
    'an unmarked missing historical original still prevents backup creation',
    () async {
      await File(oldPath).delete();
      await expectLater(
        backup.create(work('unmarked-missing')),
        throwsFormatException,
      );
      expect(await store.sourceRemoved(old), false);
      expect((await store.selection(old, 0, oldText.length)).text, oldText);
      expect(await File(currentPath).readAsString(), currentText);
      expect((await activeLibrary(root)).path, root.path);
    },
  );

  test('a legitimate missing historical original does not permit a missing current original', () async {
    await clearOld();
    await File(currentPath).delete();
    await expectLater(
      backup.create(work('missing-current')),
      throwsFormatException,
    );
    expect(await store.sourceRemoved(old), true);
    expect(await store.sourceRemoved(current), false);
    expect(
      (await store.selection(current, 0, currentText.length)).text,
      currentText,
    );
    expect((await activeLibrary(root)).path, root.path);
  });

  test('inspection refuses a correctly hashed original entry smuggled back into an intentionally pruned source archive', () async {
    await clearOld();
    final archive = await backup.create(work('extra-original'));
    final forged = await _appendOriginal(
      archive,
      File(p.join(root.path, 'forged-extra-original.bandu')),
      'originals/$old.txt',
      utf8.encode(oldText),
    );
    await expectLater(
      backup.inspect(forged),
      throwsA(
        predicate<Object>(
          (error) =>
              error is FormatException &&
              (error.message.contains('原书路径不匹配') ||
                  error.message.contains('已清理旧来源') ||
                  error.message.contains('原书或数据库缺失') ||
                  error.message.contains('清理状态不匹配')),
        ),
      ),
    );
    expect((await activeLibrary(root)).path, root.path);
    expect(await store.sourceRemoved(old), true);
    expect(await File(oldPath).exists(), false);
    expect(await File(currentPath).readAsString(), currentText);
  });

  test('backup refuses a forged non-ready historical source even with an otherwise valid removal marker', () async {
    await clearOld();
    // Model corruption in this owned synthetic library. Runtime writers are
    // guarded; archive data must be checked independently of those guards.
    await store.customStatement('DROP TRIGGER removed_source_book_write');
    await store.setState(old, 'failed');
    await expectLater(
      backup.create(work('forged-source-state')),
      throwsFormatException,
    );
    expect(await File(currentPath).readAsString(), currentText);
    expect((await activeLibrary(root)).path, root.path);
  });
}

/// Mutates only this small synthetic archive. Preserve every original record
/// and checksum, add one valid portable entry, and update its end count so the
/// rejection specifically exercises intentional source omission validation.
Future<File> _appendOriginal(
  File source,
  File output,
  String name,
  List<int> body,
) async {
  final bytes = await source.readAsBytes();
  expect(ascii.decode(bytes.sublist(0, 8)), 'BANDU01\n');
  var offset = 8;
  Map<String, dynamic> header() {
    final length = ByteData.sublistView(
      bytes,
      offset,
      offset + 4,
    ).getUint32(0, Endian.little);
    offset += 4;
    final result = jsonDecode(
      utf8.decode(bytes.sublist(offset, offset + length)),
    ) as Map<String, dynamic>;
    offset += length;
    return result;
  }

  header();
  late int endStart, count;
  while (true) {
    final start = offset, item = header();
    if (item['end'] case final int total) {
      endStart = start;
      count = total;
      break;
    }
    offset += item['length'] as int;
  }
  expect(offset, bytes.length);
  List<int> encode(Map<String, dynamic> value) {
    final payload = utf8.encode(jsonEncode(value));
    final prefix = ByteData(4)..setUint32(0, payload.length, Endian.little);
    return [...prefix.buffer.asUint8List(), ...payload];
  }

  return output.writeAsBytes([
    ...bytes.sublist(0, endStart),
    ...encode({
      'name': name,
      'length': body.length,
      'sha256': '${sha256.convert(body)}',
    }),
    ...body,
    ...encode({'end': count + 1}),
  ]);
}
