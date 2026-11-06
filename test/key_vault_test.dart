import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'vault writes only OS ciphertext and replaces an existing credential',
    () async {
      final directory = await Directory.systemTemp.createTemp('bandu-vault-');
      final values = <String, String>{};
      var counter = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemKeyVault.channel, (call) async {
            if (call.method == 'encrypt') {
              final encrypted = 'test-encrypted-${++counter}';
              values[encrypted] = call.arguments as String;
              return encrypted;
            }
            return values[call.arguments];
          });
      try {
        final vault = SystemKeyVault(directory);
        await vault.write('profile', 'synthetic-first');
        await vault.write('profile', 'synthetic-second');
        expect(await vault.read('profile'), 'synthetic-second');
        expect(
          await File('${directory.path}/profile.secret').readAsString(),
          'test-encrypted-2',
        );
        await vault.delete('profile');
        expect(await vault.read('profile'), isNull);
        await expectLater(
          vault.write('../outside', 'synthetic'),
          throwsFormatException,
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemKeyVault.channel, null);
        await directory.delete(recursive: true);
      }
    },
  );
  test('unavailable secure channel never writes plaintext', () async {
    final directory = await Directory.systemTemp.createTemp('bandu-vault-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          SystemKeyVault.channel,
          (_) async => throw PlatformException(code: 'unavailable'),
        );
    try {
      await expectLater(
        SystemKeyVault(directory).write('profile', 'synthetic'),
        throwsA(isA<PlatformException>()),
      );
      expect(await directory.list().toList(), isEmpty);
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemKeyVault.channel, null);
      await directory.delete(recursive: true);
    }
  });
}
