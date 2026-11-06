import 'dart:convert';

import 'package:bandu_reader/data/backup_credentials.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

const password = 'synthetic-credential-password';
const binding =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
void main() {
  test('credential envelope authenticates snapshot and installs only in requested vault', () async {
    final source = {
      'one': 'synthetic-credential-one',
      'two': 'synthetic-credential-two',
    };
    final values = BackupCredentials(source, password);
    final sealed = await values.seal(binding);
    expect(latin1.decode(sealed), isNot(contains(source['one'])));
    final target = MemoryVault();
    final restored = await openBackupCredentials(sealed, password, binding, {
      'one',
      'two',
    });
    expect(restored.count, 2);
    final refs = await restored.install(target);
    expect(refs.keys.toSet(), source.keys.toSet());
    expect(refs.values.toSet().length, 2);
    for (final entry in source.entries) {
      expect(refs[entry.key], startsWith('credential_'));
      expect(target.values[refs[entry.key]], entry.value);
      expect(target.values[entry.key], isNull);
    }
    expect(source.length, 2);
    restored.discard();
    await expectLater(restored.install(MemoryVault()), throwsStateError);
    values.discard();
    await expectLater(values.seal(binding), throwsStateError);
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('fresh salt and nonce produce distinct credential envelopes', () async {
    final source = BackupCredentials({'one': 'synthetic-credential'}, password);
    final a = await source.seal(binding), b = await source.seal(binding);
    expect(a, isNot(b));
    source.discard();
  }, timeout: const Timeout(Duration(minutes: 2)));
  test(
    'wrong password and modified tag never release a credential capsule',
    () async {
      final sealed = await BackupCredentials({
        'one': 'synthetic-credential',
      }, password).seal(binding);
      await expectLater(
        openBackupCredentials(sealed, 'wrong-synthetic-password', binding, {
          'one',
        }),
        throwsFormatException,
      );
      sealed[sealed.length - 1] ^= 1;
      await expectLater(
        openBackupCredentials(sealed, password, binding, {'one'}),
        throwsFormatException,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'snapshot substitution and missing API configuration reject credentials',
    () async {
      final sealed = await BackupCredentials({
        'one': 'synthetic-credential',
      }, password).seal(binding);
      await expectLater(
        openBackupCredentials(
          sealed,
          password,
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
          {'one'},
        ),
        throwsFormatException,
      );
      await expectLater(
        openBackupCredentials(sealed, password, binding, {'other'}),
        throwsFormatException,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test('invalid IDs, values and oversized collections are refused', () {
    for (final values in [
      {'../outside': 'synthetic-value'},
      {'One': 'synthetic-one', 'one': 'synthetic-two'},
      {'CON': 'synthetic-value'},
      {'valid': 'bad\nkey'},
      {'valid': ' padded '},
      {'valid': ''},
      {'valid': 'x' * 4097},
      {for (var n = 0; n < 1001; n++) 'id$n': 'synthetic-value'},
    ]) {
      expect(() => BackupCredentials(values, password), throwsFormatException);
    }
    expect(
      () => BackupCredentials({'one': 'synthetic-value'}, 'short'),
      throwsFormatException,
    );
  });
  test('caller mutation cannot alter the pending backup values', () async {
    final source = {'one': 'synthetic-credential'};
    final values = BackupCredentials(source, password);
    source.clear();
    final sealed = await values.seal(binding),
        restored = await openBackupCredentials(sealed, password, binding, {
          'one',
        }),
        vault = MemoryVault();
    final refs = await restored.install(vault);
    expect(vault.values, {refs['one']: 'synthetic-credential'});
    expect(refs['one'], isNot('one'));
    values.discard();
    restored.discard();
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('an empty credential selection still authenticates the password and snapshot', () async {
    final values = BackupCredentials({}, password);
    final sealed = await values.seal(binding);
    final restored = await openBackupCredentials(sealed, password, binding, {}),
        vault = MemoryVault();
    expect(restored.count, 0);
    await restored.install(vault);
    expect(vault.values, isEmpty);
    restored.discard();
    values.discard();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
