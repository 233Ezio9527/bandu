@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/backup_credentials.dart';
import 'package:bandu_reader/data/content_removal_schema.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_seal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

class _RecordingVault implements KeyVault {
  final writes = <String, String>{};
  @override
  Future<String?> read(String id) async => writes[id];
  @override
  Future<void> write(String id, String value) async {
    writes[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    writes.remove(id);
  }
}

void main() {
  late Directory root;
  late ReaderStore store;
  late LibraryBackup backup;
  var sequence = 0;
  setUp(() async {
    sequence = 0;
    root = await Directory.systemTemp.createTemp('bandu-full-seal-');
    final original = File(p.join(root.path, 'originals', 'source.txt'));
    await original.parent.create();
    await original.writeAsString('合成原文不应被替换。');
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    final book = await store.addBook('校验合成书', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, '合成原文不应被替换。')]);
    await store.setState(book, 'ready');
    backup = LibraryBackup(store, root, root);
  });
  tearDown(() async {
    await store.close();
    if (!p.basename(root.path).startsWith('bandu-full-seal-') ||
        !p.equals(
          root.absolute.parent.path,
          Directory.systemTemp.absolute.path,
        )) {
      throw StateError('Unexpected test directory');
    }
    await root.delete(recursive: true);
  });
  Future<BackupPreview> inspect() async => backup.inspect(
    await backup.create(Directory(p.join(root.path, 'work-${sequence++}'))),
  );
  Future<void> unchanged() async {
    expect((await activeLibrary(root)).path, root.path);
    final markers = Directory(p.join(root.path, 'library-activations'));
    expect(
      await markers.exists()
          ? await markers.list().where((f) => f.path.endsWith('.json')).length
          : 0,
      0,
    );
    expect(
      (await store.selection(1, 0, '合成原文不应被替换。'.length)).text,
      '合成原文不应被替换。',
    );
  }

  void mutate(BackupPreview preview, void Function(sql.Database) action) {
    final db = sql.sqlite3.open(p.join(preview.directory, 'reader.sqlite'));
    try {
      action(db);
    } finally {
      db.close();
    }
  }

  test('real inspection seals the complete prepared result and unknown metadata cannot bypass it', () async {
    final preview = await inspect();
    expect(preview.activationSeal, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(
      await sealRestoredLibrary(preview.directory),
      preview.activationSeal,
    );
    final forged = BackupPreview(preview.directory, {
      ...preview.metadata,
      'selectiveRestore': true,
    }, preview.bytes);
    await expectLater(backup.activate(forged), throwsFormatException);
    await unchanged();
  });

  for (final change in <String, void Function(sql.Database)>{
    'new trigger': (db) => db.execute(
      "CREATE TRIGGER untrusted_restore AFTER INSERT ON ideas BEGIN UPDATE ideas SET body='changed' WHERE id=NEW.id; END",
    ),
    'known-name trigger with different code': (db) => db.execute(
      "CREATE TRIGGER removed_explanation_owner AFTER INSERT ON ideas BEGIN UPDATE ideas SET body='changed' WHERE id=NEW.id; END",
    ),
    'view': (db) =>
        db.execute('CREATE VIEW untrusted_restore AS SELECT * FROM books'),
    'index': (db) =>
        db.execute('CREATE INDEX untrusted_restore ON books(title)'),
    'same-size row edit': (db) =>
        db.execute("UPDATE books SET title='changed' WHERE id=1"),
  }.entries) {
    test(
      '${change.key} added after inspection prevents full activation',
      () async {
        final preview = await inspect();
        mutate(preview, change.value);
        await expectLater(backup.activate(preview), throwsFormatException);
        await unchanged();
      },
    );
  }

  test(
    'only exact trusted removal guard installation preserves the logical seal',
    () async {
      final preview = await inspect();
      final restored = ReaderStore(
        File(p.join(preview.directory, 'reader.sqlite')),
      );
      try {
        final guards = await restored
            .customSelect("SELECT name FROM sqlite_master WHERE type='trigger'")
            .get();
        expect(guards.length, contentRemovalTriggerNames.length);
      } finally {
        await restored.close();
      }
      expect(
        await sealRestoredLibrary(preview.directory),
        preview.activationSeal,
      );
      await backup.activate(preview);
      expect((await activeLibrary(root)).path, preview.directory);
    },
  );

  test('managed original bytes and validated metadata remain bound to the reviewed result', () async {
    final preview = await inspect();
    final original = Directory(p.join(preview.directory, 'originals'))
        .listSync()
        .whereType<File>()
        .single;
    await original.writeAsString('不同原文不应被接受。');
    await expectLater(backup.activate(preview), throwsFormatException);
    await unchanged();
    final next = await inspect();
    final marker = File(p.join(next.directory, 'validated.json'));
    final meta =
        jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
    meta['ideas'] = 999;
    await marker.writeAsString(jsonEncode(meta));
    await expectLater(backup.activate(next), throwsFormatException);
    await unchanged();
  });

  test(
    'in-memory metadata substitution and extra staged files fail closed',
    () async {
      final preview = await inspect();
      preview.metadata['ideas'] = 999;
      await expectLater(backup.activate(preview), throwsFormatException);
      await unchanged();
      final next = await inspect();
      await File(p.join(next.directory, 'unregistered.txt'))
          .writeAsString('unexpected');
      await expectLater(backup.activate(next), throwsFormatException);
      await unchanged();
    },
  );

  test(
    'credential tampering is rejected before opening a target vault',
    () async {
      const password = 'synthetic-full-seal-password';
      await AiRepository(store).saveProfile(
        const ApiProfile(
          id: 'one',
          name: '合成',
          baseUrl: 'https://example.invalid',
          model: 'offline',
        ),
      );
      final archive = await backup.create(
        Directory(p.join(root.path, 'credential-work')),
        credentials: BackupCredentials({
          'one': 'synthetic-credential-only',
        }, password),
      );
      final preview = await backup.inspect(archive, password: password);
      final encrypted = File(p.join(preview.directory, 'credentials.bin'));
      final bytes = await encrypted.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await encrypted.writeAsBytes(bytes);
      var calls = 0;
      final vault = _RecordingVault();
      final service = LibraryBackup(
        store,
        root,
        root,
        restoreVaultFactory: (_) {
          calls++;
          return vault;
        },
      );
      await expectLater(service.activate(preview), throwsFormatException);
      expect(calls, 0);
      expect(vault.writes, isEmpty);
      preview.discardCredentials();
      await unchanged();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'explicit cancellation prevents seal work and any activation marker',
    () async {
      final preview = await inspect();
      await expectLater(
        sealRestoredLibrary(preview.directory, cancelled: () => true),
        throwsFormatException,
      );
      await expectLater(
        backup.activate(preview, cancelled: () => true),
        throwsFormatException,
      );
      await unchanged();
    },
  );
}
