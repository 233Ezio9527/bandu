@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/backup_credentials.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_identity_map.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/corrupt_backup.dart';

const _password = 'synthetic-ref-boundary-password';
const _binding =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _profile = ApiProfile(
  id: 'one',
  name: '合成接口',
  baseUrl: 'https://old.invalid',
  model: 'offline',
  credentialRef: 'foreign_device_slot',
);

class _SecondWriteFails extends MemoryVault {
  var attempts = 0;
  @override
  Future<void> write(String id, String value) async {
    if (++attempts == 2) throw StateError('synthetic second slot failure');
    await super.write(id, value);
  }
}

void main() {
  late Directory root;
  late ReaderStore store;
  late LibraryBackup backup;
  var sequence = 0;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-ref-backup-');
    final original = File('${root.path}/originals/source.txt');
    await original.parent.create(recursive: true);
    await original.writeAsString('合成原文');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    final book = await store.addBook('合成书', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, '合成原文')]);
    await store.setState(book, 'ready');
    await AiRepository(store).saveProfile(_profile);
    backup = LibraryBackup(store, root, root);
  });
  tearDown(() async {
    await store.close();
    if (!root.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-ref-backup-')) {
      throw StateError('Unexpected fixture');
    }
    await root.delete(recursive: true);
  });
  Directory work() => Directory('${root.path}/work-${sequence++}');
  Map<String, dynamic> profileConfig(
    String directory, {
    String filename = 'reader.sqlite',
  }) {
    final db = sql.sqlite3.open(
      '$directory/$filename',
      mode: sql.OpenMode.readOnly,
    );
    try {
      return jsonDecode(
        db.select('SELECT config FROM api_profiles').single['config'] as String,
      ) as Map<String, dynamic>;
    } finally {
      db.close();
    }
  }

  test(
    'portable snapshot strips refs without changing the source profile',
    () async {
      final exportWork = work();
      final file = await backup.create(exportWork);
      expect(
        profileConfig(
          exportWork.path,
          filename: 'snapshot.sqlite',
        )['credentialRef'],
        isNull,
      );
      final preview = await backup.inspect(file);
      expect(profileConfig(preview.directory)['credentialRef'], isNull);
      expect(
        (await AiRepository(store).profiles()).single.credentialRef,
        'foreign_device_slot',
      );
      expect((await activeLibrary(root)).path, root.path);
      expect((await store.usageTotals()).attempts, 0);
    },
  );

  test(
    'inspection strips a foreign ref even when a valid framed archive adds it',
    () async {
      final file = await corruptBackupDatabase(
        await backup.create(work()),
        work(),
        (db) {
          final config = Map<String, dynamic>.from(_profile.toJson());
          config['credentialRef'] = 'local_collision_slot';
          db.execute('UPDATE api_profiles SET config=? WHERE id=?', [
            jsonEncode(config),
            'one',
          ]);
        },
      );
      final preview = await backup.inspect(file);
      expect(profileConfig(preview.directory)['credentialRef'], isNull);
      await backup.activate(preview);
      final restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
      try {
        final profile = (await AiRepository(restored).profiles()).single;
        expect(profile.id, 'one');
        expect(profile.credentialRef, isNull);
        expect(await Directory('${preview.directory}/secrets').exists(), false);
        expect((await restored.usageTotals()).attempts, 0);
      } finally {
        await restored.close();
      }
    },
  );

  for (final rowId in [0, -7]) {
    test(
      'inspection strips refs from text-primary-key rowid $rowId and history',
      () async {
        final repository = AiRepository(store);
        final history = await repository.create(
          await store.selection(1, 0, 4),
          _profile,
          const CompanionSettings(profileId: 'one'),
        );
        await repository.save(
          history.update(content: '合成历史记录', status: 'complete'),
        );
        final file = await corruptBackupDatabase(
          await backup.create(work()),
          work(),
          (db) {
            db.execute('UPDATE api_profiles SET rowid=?,config=? WHERE id=?', [
              rowId,
              jsonEncode(_profile.toJson()),
              'one',
            ]);
            db.execute('UPDATE ai_explanations SET profile=?', [
              jsonEncode(_profile.toJson()),
            ]);
          },
        );
        final preview = await backup.inspect(file);
        final db = sql.sqlite3.open(
          '${preview.directory}/reader.sqlite',
          mode: sql.OpenMode.readOnly,
        );
        try {
          expect(
            db.select('SELECT rowid FROM api_profiles').single['rowid'],
            rowId,
          );
          expect(profileConfig(preview.directory)['credentialRef'], isNull);
          final stored = db
              .select('SELECT profile,content FROM ai_explanations')
              .single;
          expect(
            jsonDecode(stored['profile'] as String)['credentialRef'],
            isNull,
          );
          expect(stored['content'], '合成历史记录');
        } finally {
          db.close();
        }
        expect(
          (await repository.byId(history.id))!.profile.credentialRef,
          'foreign_device_slot',
        );
      },
    );
  }

  test('all selective profile snapshots drop device refs while remapping logical IDs', () {
    final maps = RestoreIdentityMaps(
      ids: {
        'api_profiles': {'one': 'restored_one'},
        'ai_explanations': {1: 101},
        'books': {1: 101},
        'analysis_outputs': {1: 101},
        'analysis_segments': {1: 101},
        'report_versions': {1: 101},
        'report_nodes': {1: 101},
      },
    );
    for (final entry in {
      'api_profiles': 'config',
      'ai_explanations': 'profile',
      'analysis_outputs': 'profile_json',
      'report_versions': 'profile_json',
    }.entries) {
      final row = <String, Object?>{entry.value: jsonEncode(_profile.toJson())};
      // Codec can rewrite isolated JSON fields without inventing omitted SQL columns.
      final rewritten = RestoreRowCodec.rewrite(entry.key, row, maps);
      final profile = jsonDecode(rewritten[entry.value] as String) as Map;
      expect(profile['id'], 'restored_one', reason: entry.key);
      expect(profile.containsKey('credentialRef'), false, reason: entry.key);
      expect(profile['baseUrl'], _profile.baseUrl);
      expect(
        jsonDecode(row[entry.value] as String)['credentialRef'],
        'foreign_device_slot',
      );
    }
  });

  test('selective restore preserves the local COW association and cannot borrow it for an imported profile', () async {
    final secret = File(
      '${root.path}/secrets/${_profile.credentialStorageId}.secret',
    );
    await secret.parent.create();
    await secret.writeAsString('synthetic-cow-os-ciphertext');
    await AiRepository(store).saveSettings(
      1,
      const CompanionSettings(profileId: 'one'),
    );
    final incoming = await backup.inspect(await backup.create(work()));
    final service = SelectiveRestore(store, root, root);
    final family = (await store.bookVersion(1)).familyId;
    final review = await service.review(incoming, [
      RestoreDecision(familyId: family, action: RestoreAction.copy),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(incoming, review);
    await service.activate(merged, review);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final profiles = await AiRepository(restored).profiles();
      final local = profiles.singleWhere((p) => p.id == 'one');
      final imported = profiles.singleWhere((p) => p.id != 'one');
      expect(local.credentialRef, 'foreign_device_slot');
      expect(imported.credentialRef, isNull);
      expect(imported.credentialStorageId, isNot(local.credentialStorageId));
      expect(
        await File(
          '${merged.directory}/secrets/${local.credentialStorageId}.secret',
        ).readAsString(),
        'synthetic-cow-os-ciphertext',
      );
      expect(
        await File(
          '${merged.directory}/secrets/${imported.credentialStorageId}.secret',
        ).exists(),
        false,
      );
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored.close();
    }
    expect(await secret.readAsString(), 'synthetic-cow-os-ciphertext');
  });

  test(
    'export rejects keys captured with a different profile configuration',
    () async {
      final captured = jsonEncode(_profile.toJson());
      await AiRepository(store).saveProfile(
        ApiProfile.fromJson({
          ..._profile.toJson(),
          'baseUrl': 'https://new.invalid',
          'credentialRef': 'new_local_slot',
        }),
      );
      await expectLater(
        backup.create(
          work(),
          credentials: BackupCredentials(
            {'one': 'synthetic-captured-old-key'},
            _password,
            profileConfigs: {'one': captured},
          ),
        ),
        throwsFormatException,
      );
      expect((await activeLibrary(root)).path, root.path);
      expect(
        (await AiRepository(store).profiles()).single.credentialRef,
        'new_local_slot',
      );
    },
  );

  test('matching export installs fresh associations without touching target collisions', () async {
    final target = MemoryVault()
      ..values['one'] = 'synthetic-existing-logical-key'
      ..values['foreign_device_slot'] = 'synthetic-existing-device-key';
    final service = LibraryBackup(
      store,
      root,
      root,
      restoreVaultFactory: (_) => target,
    );
    final file = await service.create(
      work(),
      credentials: BackupCredentials(
        {'one': 'synthetic-exported-key'},
        _password,
        profileConfigs: {'one': jsonEncode(_profile.toJson())},
      ),
    );
    final preview = await service.inspect(file, password: _password);
    expect(profileConfig(preview.directory)['credentialRef'], isNull);
    await service.activate(preview);
    final profile = ApiProfile.fromJson(profileConfig(preview.directory));
    expect(profile.id, 'one');
    expect(profile.credentialRef, startsWith('credential_'));
    expect(profile.credentialRef, isNot(_profile.credentialRef));
    expect(
      await target.read(profile.credentialStorageId),
      'synthetic-exported-key',
    );
    expect(target.values['one'], 'synthetic-existing-logical-key');
    expect(
      target.values['foreign_device_slot'],
      'synthetic-existing-device-key',
    );
    expect(
      (await AiRepository(store).profiles()).single.credentialRef,
      _profile.credentialRef,
    );
  });

  test('partial install failure removes only newly staged slots', () async {
    final sealed = await BackupCredentials({
      'one': 'synthetic-one',
      'two': 'synthetic-two',
    }, _password).seal(_binding);
    final restored = await openBackupCredentials(sealed, _password, _binding, {
      'one',
      'two',
    });
    final target = _SecondWriteFails()
      ..values['one'] = 'synthetic-existing-key';
    try {
      await expectLater(restored.install(target), throwsStateError);
      expect(target.attempts, 2);
      expect(target.values, {'one': 'synthetic-existing-key'});
    } finally {
      restored.discard();
    }
  });
}
