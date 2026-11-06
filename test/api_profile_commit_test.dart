import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/dispatch_profile.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/profile_commit.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _old = ApiProfile(
  id: 'logical',
  name: '合成接口',
  baseUrl: 'https://old.invalid',
  model: 'synthetic',
);
ApiProfile _edit(
  ApiProfile profile, [
  Map<String, Object?> changes = const {},
]) => ApiProfile.fromJson({...profile.toJson(), ...changes});

class _Vault implements KeyVault, CredentialVersionedVault {
  final values = <String, String>{'logical': 'synthetic-old'};
  final versions = <String, int>{};
  final entered = Completer<void>(), release = Completer<void>();
  bool hold = false, failWrite = false, failDelete = false;
  @override
  Future<Object> credentialVersion(String id) async => versions[id] ?? 0;
  @override
  Future<String?> read(String id) async => values[id];
  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
    versions[id] = (versions[id] ?? 0) + 1;
    if (!entered.isCompleted) entered.complete();
    if (hold) await release.future;
    if (failWrite) throw StateError('Synthetic encrypted write failure');
  }

  @override
  Future<void> delete(String id) async {
    if (failDelete) throw StateError('Synthetic cleanup failure');
    values.remove(id);
    versions[id] = (versions[id] ?? 0) + 1;
  }
}

class _FailureStore extends ReaderStore {
  _FailureStore() : super.forTest(NativeDatabase.memory());
  bool failInsert = false, failDelete = false;
  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    if ((failInsert &&
            statement == 'INSERT OR REPLACE INTO api_profiles VALUES(?,?)') ||
        (failDelete && statement == 'DELETE FROM api_profiles WHERE id=?')) {
      throw StateError('Synthetic SQL failure');
    }
    await super.customStatement(statement, args);
  }
}

class _UncertainRepository extends AiRepository {
  _UncertainRepository(super.store);
  @override
  Future<void> saveProfileIfCurrent(
    ApiProfile profile, {
    required ApiProfile? expected,
    void Function()? checkAllowed,
  }) async {
    await super.saveProfileIfCurrent(
      profile,
      expected: expected,
      checkAllowed: checkAllowed,
    );
    throw StateError('Synthetic lost commit acknowledgement');
  }
}

/// Observe the real publication Future after its transaction is submitted.
/// This does not intercept configuration checks, SQL, or commit outcomes.
class _PublicationObservedRepository extends AiRepository {
  _PublicationObservedRepository(super.store);
  final publicationScheduled = Completer<void>();

  @override
  Future<void> saveProfileIfCurrent(
    ApiProfile profile, {
    required ApiProfile? expected,
    void Function()? checkAllowed,
  }) {
    final publication = super.saveProfileIfCurrent(
      profile,
      expected: expected,
      checkAllowed: checkAllowed,
    );
    if (!publicationScheduled.isCompleted) publicationScheduled.complete();
    return publication;
  }
}

/// Hold only after the actual native SQLite INSERT has completed, while the
/// enclosing production transaction callback is still awaiting that statement.
class _InsertedProfileGateStore extends ReaderStore {
  _InsertedProfileGateStore(File file) : super.forTest(NativeDatabase(file));
  final inserted = Completer<void>(), releaseInsert = Completer<void>();
  bool holdInsert = false;
  List<ApiProfile> uncommittedProfiles = [];

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (holdInsert &&
        statement == 'INSERT OR REPLACE INTO api_profiles VALUES(?,?)') {
      holdInsert = false;
      uncommittedProfiles = await AiRepository(this).profiles();
      inserted.complete();
      await releaseInsert.future;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _profileCancellationTransactionTests();
  test('legacy JSON falls back to logical id; immutable refs survive task model override', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    try {
      expect(_old.toJson().containsKey('credentialRef'), false);
      expect(ApiProfile.fromJson(_old.toJson()).credentialStorageId, _old.id);
      final referenced = _edit(_old, {'credentialRef': 'credential_synthetic'});
      referenced.validate();
      final ai = AiRepository(store);
      await ai.saveProfile(referenced);
      final task = await ai.profileForTask(
        const CompanionSettings(
          profileId: 'logical',
          taskRoutes: {AiTask.analysis: AiTaskRoute(model: 'overridden')},
        ),
        AiTask.analysis,
      );
      expect(task.id, 'logical');
      expect(task.model, 'overridden');
      expect(task.credentialStorageId, 'credential_synthetic');
      expect(_old.requestIdentity(), isNot(referenced.requestIdentity()));
      expect(
        () => _edit(_old, {'credentialRef': '../outside'}).validate(),
        throwsFormatException,
      );
    } finally {
      await store.close();
    }
  });

  for (final fresh in [false, true]) {
    for (final fault in ['insert', 'read-only', 'encrypted write']) {
      test(
        '$fault failure never replaces a ${fresh ? 'new' : 'legacy'} profile key',
        () async {
          final store = _FailureStore(), vault = _Vault();
          final ai = AiRepository(store);
          try {
            if (!fresh) await ai.saveProfile(_old);
            if (fault == 'insert') store.failInsert = true;
            if (fault == 'read-only') {
              await store.customStatement('PRAGMA query_only=ON');
            }
            if (fault == 'encrypted write') vault.failWrite = true;
            await expectLater(
              commitApiProfile(
                ai,
                vault,
                _edit(_old, {'baseUrl': 'https://new.invalid'}),
                expected: fresh ? null : _old,
                newKey: 'synthetic-new',
              ),
              throwsA(anything),
            );
            final pool = await ai.profiles();
            expect(pool.length, fresh ? 0 : 1);
            if (!fresh) expect(pool.single.toJson(), _old.toJson());
            expect(vault.values, {'logical': 'synthetic-old'});
          } finally {
            await store.close();
          }
        },
      );
    }
  }

  test('staged await and cancellation retain old pairing with no published new ref', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _Vault()..hold = true;
    final ai = AiRepository(store);
    var permitted = true;
    try {
      await ai.saveProfile(_old);
      final saving = commitApiProfile(
        ai,
        vault,
        _edit(_old, {'baseUrl': 'https://new.invalid'}),
        expected: _old,
        newKey: 'synthetic-new',
        permitted: () => permitted,
      );
      final checked = expectLater(saving, throwsStateError);
      await vault.entered.future;
      final during = (await AiRepository(store).profiles()).single;
      expect(during.toJson(), _old.toJson());
      expect(
        (await captureCredential(vault, during.credentialStorageId)).key,
        'synthetic-old',
      );
      expect(vault.values.values, contains('synthetic-new'));
      permitted = false;
      vault.release.complete();
      await checked;
      expect((await ai.profiles()).single.toJson(), _old.toJson());
      expect(vault.values, {'logical': 'synthetic-old'});
    } finally {
      if (!vault.release.isCompleted) vault.release.complete();
      await store.close();
    }
  });

  test('successful same-host rotation invalidates old snapshots and keeps logical route identity', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _Vault();
    final ai = AiRepository(store);
    try {
      final book = await store.addBook('合成', '/synthetic');
      await ai.saveProfile(_old);
      await ai.saveSettings(
        book,
        const CompanionSettings(profileId: 'logical'),
      );
      final oldCredential = await captureCredential(
        vault,
        _old.credentialStorageId,
      );
      final current = await commitApiProfile(
        ai,
        vault,
        _old,
        expected: _old,
        newKey: 'synthetic-new',
      );
      expect(current.id, _old.id);
      expect(current.credentialRef, isNotNull);
      expect(current.credentialStorageId, isNot(_old.id));
      expect(
        (await captureCredential(vault, current.credentialStorageId)).key,
        'synthetic-new',
      );
      expect(vault.values[_old.id], 'synthetic-old');
      await oldCredential
          .requireCurrent(); // Slot unchanged; profile guard must reject it.
      await expectLater(
        requireCurrentTaskCredential(
          ai,
          book,
          AiTask.explanation,
          _old,
          oldCredential,
        ),
        throwsStateError,
      );
      expect((await ai.settings(book)).profileId, 'logical');
    } finally {
      await store.close();
    }
  });

  test('blank key deliberately retains exact key across endpoint edits; stale editor cannot borrow rotation', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _Vault();
    final ai = AiRepository(store);
    try {
      await ai.saveProfile(_old);
      final retained = await commitApiProfile(
        ai,
        vault,
        _edit(_old, {'baseUrl': 'https://intentional.invalid'}),
        expected: _old,
      );
      expect(retained.credentialRef, isNull);
      expect(vault.values, {'logical': 'synthetic-old'});
      final rotated = await commitApiProfile(
        ai,
        vault,
        retained,
        expected: retained,
        newKey: 'synthetic-new',
      );
      await expectLater(
        commitApiProfile(
          ai,
          vault,
          _edit(retained, {'model': 'stale'}),
          expected: retained,
        ),
        throwsStateError,
      );
      await expectLater(
        commitApiProfile(
          ai,
          vault,
          _edit(retained, {'model': 'stale'}),
          expected: retained,
          newKey: 'synthetic-stale',
        ),
        throwsStateError,
      );
      expect((await ai.profiles()).single.toJson(), rotated.toJson());
      expect(vault.values.values, isNot(contains('synthetic-stale')));
      await expectLater(
        commitApiProfile(
          ai,
          vault,
          _edit(_old, {'id': 'fresh'}),
          expected: null,
        ),
        throwsStateError,
      );
    } finally {
      await store.close();
    }
  });

  test('a lost commit acknowledgement retains the published slot', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory()),
        vault = _Vault();
    final ai = AiRepository(store);
    try {
      await ai.saveProfile(_old);
      await expectLater(
        commitApiProfile(
          _UncertainRepository(store),
          vault,
          _edit(_old, {'baseUrl': 'https://new.invalid'}),
          expected: _old,
          newKey: 'synthetic-new',
        ),
        throwsStateError,
      );
      final published = (await ai.profiles()).single;
      expect(published.baseUrl, 'https://new.invalid');
      expect(await vault.read(published.credentialStorageId), 'synthetic-new');
      expect(vault.values[_old.id], 'synthetic-old');
    } finally {
      await store.close();
    }
  });

  test('competing editor commits publish one tuple and remove only the losing staged slot', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final ai = AiRepository(store), vault = _Vault()..hold = true;
    Future<Object> save(String endpoint, String key) async {
      try {
        return await commitApiProfile(
          ai,
          vault,
          _edit(_old, {'baseUrl': endpoint}),
          expected: _old,
          newKey: key,
        );
      } catch (error) {
        return error;
      }
    }

    try {
      await ai.saveProfile(_old);
      final first = save('https://first.invalid', 'synthetic-first');
      final second = save('https://second.invalid', 'synthetic-second');
      final watch = Stopwatch()..start();
      while (vault.values.length != 3) {
        if (watch.elapsed > const Duration(seconds: 5)) {
          throw StateError('Both synthetic stages did not reach the gate');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect((await ai.profiles()).single.toJson(), _old.toJson());
      vault.release.complete();
      final results = await Future.wait([first, second]);
      expect(results.whereType<ApiProfile>(), hasLength(1));
      expect(results.whereType<StateError>(), hasLength(1));
      final current = (await ai.profiles()).single;
      expect(current.toJson(), results.whereType<ApiProfile>().single.toJson());
      final winningKey = current.baseUrl == 'https://first.invalid'
          ? 'synthetic-first'
          : 'synthetic-second';
      expect(vault.values, {
        'logical': 'synthetic-old',
        current.credentialStorageId: winningKey,
      });
    } finally {
      if (!vault.release.isCompleted) vault.release.complete();
      await store.close();
    }
  });

  test('encrypted delete failure reports incomplete cleanup after metadata removal', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final ai = AiRepository(store), vault = _Vault()..failDelete = true;
    try {
      await ai.saveProfile(_old);
      expect(await deleteApiProfile(ai, vault, _old), false);
      expect(await ai.profiles(), isEmpty);
      expect(vault.values, {'logical': 'synthetic-old'});
    } finally {
      await store.close();
    }
  });

  test('failed orphan cleanup leaves only an unreachable staged key', () async {
    final store = _FailureStore(), vault = _Vault()..failDelete = true;
    final ai = AiRepository(store);
    try {
      await ai.saveProfile(_old);
      store.failInsert = true;
      await expectLater(
        commitApiProfile(
          ai,
          vault,
          _old,
          expected: _old,
          newKey: 'synthetic-orphan',
        ),
        throwsStateError,
      );
      expect(vault.values.values, contains('synthetic-orphan'));
      final current = (await ai.profiles()).single;
      expect(current.toJson(), _old.toJson());
      expect(await vault.read(current.credentialStorageId), 'synthetic-old');
    } finally {
      await store.close();
    }
  });

  test('file-backed reopen before and after publication preserves complete durable pairing', () async {
    final directory = await Directory.systemTemp.createTemp('bandu-commit-');
    final file = File('${directory.path}/library.db'), vault = _Vault();
    ReaderStore? store;
    try {
      store = ReaderStore.forTest(NativeDatabase(file));
      await AiRepository(store).saveProfile(_old);
      // Simulate process interruption after staging but before metadata commit.
      await vault.write('credential_unpublished', 'synthetic-unpublished');
      await store.close();
      store = ReaderStore.forTest(NativeDatabase(file));
      final before = (await AiRepository(store).profiles()).single;
      expect(before.toJson(), _old.toJson());
      expect(await vault.read(before.credentialStorageId), 'synthetic-old');
      final committed = await commitApiProfile(
        AiRepository(store),
        vault,
        _edit(_old, {'baseUrl': 'https://new.invalid'}),
        expected: before,
        newKey: 'synthetic-committed',
      );
      await store.close();
      store = ReaderStore.forTest(NativeDatabase(file));
      final after = (await AiRepository(store).profiles()).single;
      expect(after.toJson(), committed.toJson());
      expect(after.baseUrl, 'https://new.invalid');
      expect(
        await vault.read(after.credentialStorageId),
        'synthetic-committed',
      );
    } finally {
      await store?.close();
      await directory.delete(recursive: true);
    }
  });

  test(
    'delete failure retains key; shared slot remains until final owner deleted',
    () async {
      final store = _FailureStore(), vault = _Vault();
      final ai = AiRepository(store);
      try {
        await ai.saveProfile(_old);
        final current = await commitApiProfile(
          ai,
          vault,
          _old,
          expected: _old,
          newKey: 'synthetic-new',
        );
        store.failDelete = true;
        await expectLater(
          deleteApiProfile(ai, vault, current),
          throwsStateError,
        );
        expect(await vault.read(current.credentialStorageId), 'synthetic-new');
        expect((await ai.profiles()).single.toJson(), current.toJson());
        store.failDelete = false;
        final shared = _edit(current, {'id': 'shared'});
        await ai.saveProfile(shared);
        expect(await deleteApiProfile(ai, vault, current), true);
        expect(await vault.read(shared.credentialStorageId), 'synthetic-new');
        await expectLater(
          deleteApiProfile(ai, vault, current),
          throwsStateError,
        );
        expect(await deleteApiProfile(ai, vault, shared), true);
        expect(await vault.read(shared.credentialStorageId), isNull);
        expect(vault.values[_old.id], 'synthetic-old');
      } finally {
        await store.close();
      }
    },
  );

  test(
    'exclusive system slot writes ciphertext and never overwrites a collision',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'bandu-new-slot-',
      );
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemKeyVault.channel, (call) async {
            if (call.method == 'encrypt') {
              calls++;
              return 'synthetic-ciphertext';
            }
            return 'synthetic-key';
          });
      try {
        final vault = SystemKeyVault(directory);
        await vault.writeNew('fresh', 'synthetic-key');
        expect(
          await File('${directory.path}/fresh.secret').readAsString(),
          'synthetic-ciphertext',
        );
        await expectLater(
          vault.writeNew('fresh', 'synthetic-replacement'),
          throwsA(isA<CredentialSlotExists>()),
        );
        expect(calls, 1);
        expect(
          await File('${directory.path}/fresh.secret').readAsString(),
          'synthetic-ciphertext',
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              SystemKeyVault.channel,
              (_) async =>
                  throw PlatformException(code: 'synthetic-unavailable'),
            );
        await expectLater(
          vault.writeNew('failed', 'synthetic-key'),
          throwsA(isA<PlatformException>()),
        );
        expect(await File('${directory.path}/failed.secret').exists(), false);
        expect(
          await File('${directory.path}/fresh.secret').readAsString(),
          'synthetic-ciphertext',
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemKeyVault.channel, null);
        await directory.delete(recursive: true);
      }
    },
  );
}

void _profileCancellationTransactionTests() {
  for (final mode in ['create', 'replace-key', 'reuse-key']) {
    test(
      'profile cancel transaction queued $mode preserves durable old state',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'bandu-profile-cancel-queued-',
        );
        final database = File('${directory.path}/reader.sqlite');
        final store = ReaderStore.forTest(NativeDatabase(database));
        final ai = _PublicationObservedRepository(store);
        final vault = _Vault();
        vault.values.clear();
        vault.values['other_default'] = 'synthetic-unrelated';
        if (mode != 'create') vault.values[_old.id] = 'synthetic-old';
        final entered = Completer<void>(), release = Completer<void>();
        Future<void>? blocking;
        Future<Object>? saving;
        ReaderStore? reopened;
        var permitted = true;
        try {
          if (mode != 'create') await ai.saveProfile(_old);
          await ai.saveProfile(
            _edit(_old, {
              'id': 'other_default',
              'baseUrl': 'https://unrelated.invalid',
              'isDefault': true,
            }),
          );
          final before = [
            for (final profile in await ai.profiles()) profile.toJson(),
          ];
          final beforeKeys = Map<String, String>.of(vault.values);
          final revision = ai.dispatchRevision(-1).pool;
          blocking = store.transaction(() async {
            // Acquire the real native SQLite writer transaction before the save
            // is submitted from the outer zone. No clock delay is involved.
            await store.customStatement(
              'UPDATE api_profiles SET id=id WHERE 0',
            );
            entered.complete();
            await release.future;
          });
          await entered.future.timeout(const Duration(seconds: 10));
          saving =
              commitApiProfile(
                ai,
                vault,
                _edit(_old, {
                  'baseUrl': 'https://changed.invalid',
                  'isDefault': true,
                }),
                expected: mode == 'create' ? null : _old,
                newKey: mode == 'reuse-key' ? '' : 'synthetic-new',
                permitted: () => permitted,
              ).then<Object>(
                (profile) => profile,
                onError: (Object error) => error,
              );
          await ai.publicationScheduled.future.timeout(
            const Duration(seconds: 10),
          );
          expect(ai.dispatchRevision(-1).pool, revision + 1);
          expect(release.isCompleted, false);
          if (mode != 'reuse-key') {
            expect(vault.values.values, contains('synthetic-new'));
          }
          permitted = false;
          release.complete();
          await blocking;
          final outcome = await saving;
          await store.close();
          reopened = ReaderStore.forTest(NativeDatabase(database));
          final persisted = [
            for (final profile in await AiRepository(reopened).profiles())
              profile.toJson(),
          ];
          expect(
            {
              'rejectedAsCancelled':
                  outcome is StateError &&
                  outcome.message.toString().contains('取消'),
              'profilesAfterFileReopen': persisted,
              'encryptedVaultValues': vault.values,
            },
            {
              'rejectedAsCancelled': true,
              'profilesAfterFileReopen': before,
              'encryptedVaultValues': beforeKeys,
            },
          );
        } finally {
          if (!release.isCompleted) release.complete();
          await blocking;
          await saving;
          await reopened?.close();
          await store.close();
          await directory.delete(recursive: true);
        }
      },
    );
  }

  test('profile cancel transaction after SQL insert rolls back default and pairing', () async {
    final directory = await Directory.systemTemp.createTemp(
      'bandu-profile-cancel-inserted-',
    );
    final database = File('${directory.path}/reader.sqlite');
    final store = _InsertedProfileGateStore(database);
    final ai = AiRepository(store), vault = _Vault();
    vault.values['other_default'] = 'synthetic-unrelated';
    Future<Object>? saving;
    ReaderStore? reopened;
    var permitted = true;
    try {
      await ai.saveProfile(_old);
      await ai.saveProfile(
        _edit(_old, {
          'id': 'other_default',
          'baseUrl': 'https://unrelated.invalid',
          'isDefault': true,
        }),
      );
      final before = [
        for (final profile in await ai.profiles()) profile.toJson(),
      ];
      final beforeKeys = Map<String, String>.of(vault.values);
      store.holdInsert = true;
      saving = commitApiProfile(
        ai,
        vault,
        _edit(_old, {'baseUrl': 'https://changed.invalid', 'isDefault': true}),
        expected: _old,
        newKey: 'synthetic-new',
        permitted: () => permitted,
      ).then<Object>((profile) => profile, onError: (Object error) => error);
      await store.inserted.future.timeout(const Duration(seconds: 10));
      final inserted = store.uncommittedProfiles.singleWhere(
        (p) => p.id == _old.id,
      );
      expect(inserted.baseUrl, 'https://changed.invalid');
      expect(inserted.isDefault, true);
      expect(inserted.credentialRef, isNotNull);
      expect(vault.values[inserted.credentialStorageId], 'synthetic-new');
      expect(
        store.uncommittedProfiles
            .singleWhere((p) => p.id == 'other_default')
            .isDefault,
        false,
      );
      permitted = false;
      store.releaseInsert.complete();
      final outcome = await saving;
      await store.close();
      reopened = ReaderStore.forTest(NativeDatabase(database));
      expect(
        {
          'rejectedAsCancelled':
              outcome is StateError &&
              outcome.message.toString().contains('取消'),
          'profilesAfterFileReopen': [
            for (final profile in await AiRepository(reopened).profiles())
              profile.toJson(),
          ],
          'encryptedVaultValues': vault.values,
        },
        {
          'rejectedAsCancelled': true,
          'profilesAfterFileReopen': before,
          'encryptedVaultValues': beforeKeys,
        },
      );
    } finally {
      if (!store.releaseInsert.isCompleted) store.releaseInsert.complete();
      await saving;
      await reopened?.close();
      await store.close();
      await directory.delete(recursive: true);
    }
  });
}
