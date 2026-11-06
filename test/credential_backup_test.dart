import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/backup_credentials.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

class _FailingVault implements KeyVault {
  @override
  Future<String?> read(String id) async => null;
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('synthetic target vault failure');
  @override
  Future<void> delete(String id) async {}
}

void main() {
  late Directory root;
  late ReaderStore store;
  late LibraryBackup backup;
  late MemoryVault target;
  late List<String> destinations;
  const password = 'synthetic-backup-password';
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-key-backup-');
    final source = File('${root.path}/originals/book.txt');
    await source.parent.create(recursive: true);
    await source.writeAsString('银狐原文');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    final id = await store.addBook('银狐', source.path);
    await store.addBlocks(id, [const TextBlock(0, 0, '银狐原文')]);
    await store.setState(id, 'ready');
    await AiRepository(store).saveProfile(
      const ApiProfile(
        id: 'one',
        name: '合成接口',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    target = MemoryVault();
    destinations = [];
    backup = LibraryBackup(
      store,
      root,
      root,
      restoreVaultFactory: (directory) {
        destinations.add(directory.path);
        return target;
      },
    );
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  test('optional credentials use format2 and stay sealed until confirmed activation', () async {
    final credentials = BackupCredentials({
      'one': 'synthetic-api-credential-one',
    }, password);
    final file = await backup.create(
      Directory('${root.path}/work'),
      credentials: credentials,
    );
    expect(credentials.count, 0);
    expect(
      latin1.decode(await file.readAsBytes()),
      isNot(contains('synthetic-api-credential-one')),
    );
    final preview = await backup.inspect(file, password: password);
    try {
      expect(preview.metadata['version'], 2);
      expect(preview.includesCredentials, true);
      expect(preview.credentialsCount, 1);
      expect(target.values, isEmpty);
      expect(destinations, isEmpty);
      expect((await activeLibrary(root)).path, root.path);
      await backup.activate(preview);
      expect(target.values.values, ['synthetic-api-credential-one']);
      expect(target.values.keys.single, startsWith('credential_'));
      expect(
        destinations.single,
        '${preview.directory}${Platform.pathSeparator}secrets',
      );
      expect((await activeLibrary(root)).path, preview.directory);
      expect(
        await File('${preview.directory}/credentials.bin').exists(),
        false,
      );
      final copy = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final profile = (await AiRepository(copy).profiles()).single;
        expect(profile.id, 'one');
        expect(profile.credentialRef, target.values.keys.single);
        expect(
          await target.read(profile.credentialStorageId),
          'synthetic-api-credential-one',
        );
        expect((await copy.books()).single.units, 4);
      } finally {
        await copy.close();
      }
    } finally {
      preview.discardCredentials();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  test(
    'no-key format1 is unchanged and does not install or require credentials',
    () async {
      final file = await backup.create(Directory('${root.path}/work'));
      final preview = await backup.inspect(file);
      try {
        expect(preview.metadata['version'], 1);
        expect(preview.includesCredentials, false);
        expect(preview.credentialsCount, 0);
        await backup.activate(preview);
        expect(destinations, isEmpty);
        expect(target.values, isEmpty);
      } finally {
        preview.discardCredentials();
      }
    },
  );
  test(
    'password omission and wrong password never activate the existing library',
    () async {
      final file = await backup.create(
        Directory('${root.path}/work'),
        credentials: BackupCredentials({
          'one': 'synthetic-api-credential',
        }, password),
      );
      await expectLater(backup.inspect(file), throwsFormatException);
      await expectLater(
        backup.inspect(file, password: 'wrong-synthetic-password'),
        throwsFormatException,
      );
      expect((await activeLibrary(root)).path, root.path);
      expect(destinations, isEmpty);
      expect(target.values, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'unknown credential profile fails before a usable archive is returned',
    () async {
      await expectLater(
        backup.create(
          Directory('${root.path}/work'),
          credentials: BackupCredentials({
            'absent': 'synthetic-api-credential',
          }, password),
        ),
        throwsFormatException,
      );
      expect((await activeLibrary(root)).path, root.path);
      expect(target.values, isEmpty);
    },
  );
  test('failed secure-vault write leaves activation unchanged', () async {
    final file = await backup.create(
      Directory('${root.path}/work'),
      credentials: BackupCredentials({
        'one': 'synthetic-api-credential',
      }, password),
    );
    final preview = await backup.inspect(file, password: password);
    try {
      final failing = LibraryBackup(
        store,
        root,
        root,
        restoreVaultFactory: (_) => _FailingVault(),
      );
      await expectLater(failing.activate(preview), throwsStateError);
      expect((await activeLibrary(root)).path, root.path);
      expect(target.values, isEmpty);
      expect(await File('${preview.directory}/credentials.bin').exists(), true);
    } finally {
      preview.discardCredentials();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  test(
    'cancelled preview never opens a target vault and may be safely discarded',
    () async {
      final file = await backup.create(
        Directory('${root.path}/work'),
        credentials: BackupCredentials({
          'one': 'synthetic-api-credential',
        }, password),
      );
      final preview = await backup.inspect(file, password: password);
      preview.discardCredentials();
      await Directory(preview.directory).delete(recursive: true);
      expect((await activeLibrary(root)).path, root.path);
      expect(destinations, isEmpty);
      expect(target.values, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
