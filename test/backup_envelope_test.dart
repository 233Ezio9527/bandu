import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/data/backup_envelope.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late Map<String, dynamic> fixture;
  late File independent;
  late String password;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-envelope-test-');
    fixture = jsonDecode(
      await File('test/fixtures/backup-envelope/expected.json').readAsString(),
    ) as Map<String, dynamic>;
    password = fixture['password'] as String;
    independent = File('test/fixtures/backup-envelope/independent.bandu');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test('opens Python AESGCM/PBKDF2 fixture with exact Unicode bytes', () async {
    expect(await isEncryptedBackup(independent), true);
    final file = await decryptBackupEnvelope(
      independent,
      File('${root.path}/plain'),
      password,
    );
    expect(await file.length(), fixture['plaintextBytes']);
    expect(
      (await sha256.bind(file.openRead()).first).toString(),
      fixture['plaintextSha256'],
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
  test(
    'multi-chunk round trip uses fresh salt and nonce and preserves input',
    () async {
      final bytes = Uint8List.fromList(
        List.generate(200001, (i) => (i * 31) % 251),
      );
      final source = File('${root.path}/source');
      await source.writeAsBytes(bytes);
      final a = await encryptBackupEnvelope(
            source,
            File('${root.path}/a.bandu'),
            password,
          ),
          b = await encryptBackupEnvelope(
            source,
            File('${root.path}/b.bandu'),
            password,
          );
      expect(await a.readAsBytes(), isNot(await b.readAsBytes()));
      final restored = await decryptBackupEnvelope(
        a,
        File('${root.path}/restored'),
        password,
      );
      expect(await restored.readAsBytes(), bytes);
      expect(await source.readAsBytes(), bytes);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
  for (final fault in [
    'wrong-password',
    'ciphertext',
    'final-tag',
    'truncated',
    'appended',
  ]) {
    test('rejects $fault and removes only its own partial output', () async {
      final bytes = await independent.readAsBytes();
      final size = ByteData.sublistView(
        bytes,
        8,
        12,
      ).getUint32(0, Endian.little);
      late List<int> changed;
      if (fault == 'ciphertext') {
        bytes[12 + size + 4 + 10] ^= 1;
        changed = bytes;
      } else if (fault == 'final-tag') {
        bytes[bytes.length - 1] ^= 1;
        changed = bytes;
      } else if (fault == 'truncated') {
        changed = bytes.sublist(0, bytes.length - 1);
      } else if (fault == 'appended') {
        changed = [...bytes, 1];
      } else {
        changed = bytes;
      }
      final source = File('${root.path}/input.bandu');
      await source.writeAsBytes(changed);
      final output = File('${root.path}/output');
      await expectLater(
        decryptBackupEnvelope(
          source,
          output,
          fault == 'wrong-password' ? '合成错误密码0000' : password,
        ),
        throwsFormatException,
      );
      expect(await output.exists(), false);
      expect(await source.readAsBytes(), changed);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
  test(
    'untrusted KDF and oversized header parameters are rejected before output',
    () async {
      final bytes = await independent.readAsBytes();
      final size = ByteData.sublistView(
        bytes,
        8,
        12,
      ).getUint32(0, Endian.little);
      final header = jsonDecode(
        utf8.decode(bytes.sublist(12, 12 + size)),
      ) as Map<String, dynamic>;
      header['iterations'] = 1;
      final raw = utf8.encode(jsonEncode(header));
      final length = Uint8List(4)
        ..buffer.asByteData().setUint32(0, raw.length, Endian.little);
      final source = File('${root.path}/bad.bandu');
      await source.writeAsBytes([
        ...bytes.take(8),
        ...length,
        ...raw,
        ...bytes.skip(12 + size),
      ]);
      final output = File('${root.path}/plain');
      await expectLater(
        decryptBackupEnvelope(source, output, password),
        throwsFormatException,
      );
      expect(await output.exists(), false);
      final tooLarge = Uint8List.fromList(bytes);
      ByteData.sublistView(
        tooLarge,
        8,
        12,
      ).setUint32(0, 0xffffffff, Endian.little);
      await source.writeAsBytes(tooLarge);
      await expectLater(
        decryptBackupEnvelope(source, output, password),
        throwsFormatException,
      );
      expect(await output.exists(), false);
    },
  );
  test('existing destinations are never overwritten or removed', () async {
    final output = File('${root.path}/existing');
    await output.writeAsString('保留文件');
    await expectLater(
      decryptBackupEnvelope(independent, output, password),
      throwsA(isA<FileSystemException>()),
    );
    expect(await output.readAsString(), '保留文件');
    await expectLater(
      encryptBackupEnvelope(independent, output, password),
      throwsA(isA<FileSystemException>()),
    );
    expect(await output.readAsString(), '保留文件');
  }, timeout: const Timeout(Duration(minutes: 3)));
  test('swapping equal-length authenticated chunks is rejected', () async {
    final source = File('${root.path}/source');
    await source.writeAsBytes(List.generate(200001, (i) => i % 251));
    final encrypted = await encryptBackupEnvelope(
      source,
      File('${root.path}/original.bandu'),
      password,
    );
    final bytes = await encrypted.readAsBytes();
    final start =
        12 + ByteData.sublistView(bytes, 8, 12).getUint32(0, Endian.little);
    const frameBytes = 65536 + 20;
    final first = bytes.sublist(start, start + frameBytes),
        second = bytes.sublist(start + frameBytes, start + frameBytes * 2);
    bytes.setRange(start, start + frameBytes, second);
    bytes.setRange(start + frameBytes, start + frameBytes * 2, first);
    final modified = File('${root.path}/swapped.bandu');
    await modified.writeAsBytes(bytes);
    final restored = File('${root.path}/restored');
    await expectLater(
      decryptBackupEnvelope(modified, restored, password),
      throwsFormatException,
    );
    expect(await restored.exists(), false);
  }, timeout: const Timeout(Duration(minutes: 2)));
  test(
    'password policy rejects empty or excessive input before creating output',
    () async {
      expect(() => validateBackupPassword('short'), throwsFormatException);
      expect(() => validateBackupPassword(' ' * 8), throwsFormatException);
      expect(() => validateBackupPassword('x' * 1025), throwsFormatException);
      expect(() => validateBackupPassword('  合成口令1234  '), returnsNormally);
      final source = File('${root.path}/normal.bandu');
      await source.writeAsString('BANDU01\n合成普通备份');
      expect(await isEncryptedBackup(source), false);
    },
  );
}
