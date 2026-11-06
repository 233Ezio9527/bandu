import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'ingest_worker.dart';

String? sourceFormatForName(String name) =>
    switch (p.extension(name).toLowerCase()) {
      '.txt' => 'txt',
      '.md' => 'md',
      '.epub' => 'epub',
      '.pdf' => 'pdf',
      '.zip' || '.cbz' => 'comic',
      _ => null,
    };

class SourceFingerprint {
  const SourceFingerprint(this.sha256, this.bytes);
  final String sha256;
  final int bytes;
  @override
  bool operator ==(Object other) =>
      other is SourceFingerprint &&
      other.sha256 == sha256 &&
      other.bytes == bytes;
  @override
  int get hashCode => Object.hash(sha256, bytes);
}

class _DigestResult implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// Feed the same bounded chunks that are written to a managed original. Never
/// retains source chunks or confuses encoded bytes with canonical UTF-16 units.
class SourceFingerprintBuilder {
  SourceFingerprintBuilder() {
    _sink = sha256.startChunkedConversion(_result);
  }
  final _result = _DigestResult();
  late final ByteConversionSink _sink;
  int _bytes = 0;
  SourceFingerprint? _finished;

  void add(List<int> chunk) {
    if (_finished != null) throw StateError('原文件指纹已完成');
    _sink.add(chunk);
    _bytes += chunk.length;
  }

  SourceFingerprint finish() {
    if (_finished != null) return _finished!;
    _sink.close();
    return _finished = SourceFingerprint(_result.value!.toString(), _bytes);
  }
}

/// Used for legacy managed originals whose byte fingerprint was not recorded.
/// A single 64 KiB read is live at a time; cancellation preserves prior indexes.
Future<SourceFingerprint> fingerprintLocalFile(
  File file, {
  bool Function()? cancelled,
  void Function(int)? onProgress,
}) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FileSystemException('原文件不存在或不是普通文件');
  }
  final before = await file.stat();
  final input = await file.open(), builder = SourceFingerprintBuilder();
  try {
    var total = 0;
    while (true) {
      if (cancelled?.call() == true) throw ImportCancelled();
      final chunk = await input.read(64 * 1024);
      if (chunk.isEmpty) break;
      builder.add(chunk);
      total += chunk.length;
      onProgress?.call(total);
    }
    if (cancelled?.call() == true) throw ImportCancelled();
    final after = await file.stat();
    if (before.modified != after.modified ||
        before.size != after.size ||
        total != after.size) {
      throw StateError('原文件在检查期间发生变化，请重试');
    }
    return builder.finish();
  } finally {
    builder.finish();
    await input.close();
  }
}
