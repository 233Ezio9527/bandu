import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('exact encoded bytes have the same digest across arbitrary chunk boundaries', () {
    final bytes = utf8.encode('\ufeff银狐\r\n等待旅人。');
    for (final width in [1, 2, 3, 7, 64]) {
      final builder = SourceFingerprintBuilder();
      for (var at = 0; at < bytes.length; at += width) {
        builder.add(bytes.sublist(at, (at + width).clamp(0, bytes.length)));
      }
      final result = builder.finish();
      expect(result.sha256, sha256.convert(bytes).toString());
      expect(result.bytes, bytes.length);
      expect(identical(result, builder.finish()), true);
      expect(() => builder.add([0]), throwsStateError);
    }
  });
  test('empty originals and line-ending differences retain distinct byte identities', () {
    expect(
      SourceFingerprintBuilder().finish(),
      SourceFingerprint(sha256.convert([]).toString(), 0),
    );
    final a = SourceFingerprintBuilder()..add(utf8.encode('银狐\n'));
    final b = SourceFingerprintBuilder()..add(utf8.encode('银狐\r\n'));
    expect(a.finish(), isNot(b.finish()));
  });
  test(
    'legacy file reads are bounded, cancellable and close the file handle',
    () async {
      final parent = Directory('D:/codex-toolchains/temp/bandu');
      await parent.create(recursive: true);
      final root = await parent.createTemp('source-fingerprint-v041-');
      try {
        final file = File('${root.path}/original.txt');
        final data = List<int>.generate(200000, (i) => i % 251);
        await file.writeAsBytes(data);
        final progress = <int>[];
        final result = await fingerprintLocalFile(
          file,
          onProgress: progress.add,
        );
        expect(
          result,
          SourceFingerprint(sha256.convert(data).toString(), data.length),
        );
        expect(progress, [65536, 131072, 196608, 200000]);
        var stopped = false;
        await expectLater(
          fingerprintLocalFile(
            file,
            cancelled: () => stopped,
            onProgress: (_) {
              stopped = true;
            },
          ),
          throwsA(isA<ImportCancelled>()),
        );
        // Windows refuses this rename when the cancelled reader leaked its handle.
        final renamed = await file.rename('${root.path}/renamed.txt');
        expect(await renamed.length(), data.length);
        await expectLater(
          fingerprintLocalFile(File(root.path)),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        if (!root.path
            .replaceAll('\\', '/')
            .contains('/temp/bandu/source-fingerprint-v041-')) {
          throw StateError('Unexpected test root');
        }
        await root.delete(recursive: true);
      }
    },
  );
}
