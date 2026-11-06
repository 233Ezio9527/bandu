import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const maxMarkdownImageBytes = 8 * 1024 * 1024;

class MarkdownAsset {
  const MarkdownAsset(
    this.target, {
    this.bytes,
    this.sha256Hex = '',
    this.notice = '',
  });
  final String target, sha256Hex, notice;
  final Uint8List? bytes;
}

abstract interface class MarkdownAssetAccess {
  Future<MarkdownAsset> load(String target);
  Future<void> replace(
    String target,
    String filename,
    Stream<List<int>> source, {
    bool Function()? cancelled,
  });
}

Future<MarkdownAsset> readMarkdownAssetStream(
  String target,
  String filename,
  Stream<List<int>> source, {
  bool Function()? cancelled,
}) async {
  if (![
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
  ].contains(p.extension(filename).toLowerCase())) {
    return MarkdownAsset(target, notice: '请选择 PNG、JPEG、WebP、GIF 或 BMP 图片');
  }
  final output = BytesBuilder(copy: false);
  await for (final chunk in source) {
    if (cancelled?.call() == true) throw StateError('图片收录已取消');
    if (output.length + chunk.length > maxMarkdownImageBytes) {
      throw const FormatException('图片超过 8 MiB，未收录');
    }
    output.add(chunk);
  }
  final bytes = output.takeBytes();
  if (!_rasterHeader(bytes)) {
    return MarkdownAsset(target, notice: '图片格式无效，未替换已有图片');
  }
  if (cancelled?.call() == true) throw StateError('图片收录已取消');
  return MarkdownAsset(
    target,
    bytes: bytes,
    sha256Hex: sha256.convert(bytes).toString(),
  );
}

/// Resolve only ordinary, relative raster-image references within an explicitly
/// supplied import directory. Remote/data/file URIs never cause file or network
/// access. Both path separators and percent-encoded traversal are checked.
String? markdownLocalResource(String target) {
  if (target.isEmpty ||
      target.length > 4096 ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(target)) {
    return null;
  }
  // Uri parsing normalizes dot segments, including encoded ones. Inspect the
  // original spelling before that information can disappear.
  try {
    final raw = Uri.decodeComponent(target);
    if (raw.split('/').any((s) => s == '..') || raw.contains('\\')) return null;
  } catch (_) {
    return null;
  }
  final uri = Uri.tryParse(target);
  if (uri == null ||
      uri.hasScheme ||
      uri.hasAuthority ||
      uri.hasQuery ||
      uri.hasFragment) {
    return null;
  }
  String decoded;
  try {
    decoded = Uri.decodeComponent(uri.path);
  } catch (_) {
    return null;
  }
  if (decoded.isEmpty ||
      decoded.contains('\\') ||
      decoded.contains(':') ||
      decoded.startsWith('/') ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(decoded)) {
    return null;
  }
  final parts = decoded.split('/');
  if (parts.any((s) => s.isEmpty || s == '..')) return null;
  final normalized = p.posix.normalize(decoded);
  if (normalized == '.' ||
      normalized.startsWith('../') ||
      ![
        '.png',
        '.jpg',
        '.jpeg',
        '.webp',
        '.gif',
        '.bmp',
      ].contains(p.posix.extension(normalized).toLowerCase())) {
    return null;
  }
  return normalized;
}

bool _rasterHeader(Uint8List data) =>
    data.length >= 12 &&
    ((data[0] == 137 &&
            data[1] == 80 &&
            data[2] == 78 &&
            data[3] == 71 &&
            data[4] == 13 &&
            data[5] == 10 &&
            data[6] == 26 &&
            data[7] == 10) ||
        (data[0] == 255 && data[1] == 216 && data[2] == 255) ||
        (String.fromCharCodes(data.sublist(0, 4)) == 'RIFF' &&
            String.fromCharCodes(data.sublist(8, 12)) == 'WEBP') ||
        (String.fromCharCodes(data.sublist(0, 6)) == 'GIF87a' ||
            String.fromCharCodes(data.sublist(0, 6)) == 'GIF89a') ||
        (data[0] == 66 && data[1] == 77));

Future<MarkdownAsset> readMarkdownAsset(
  String target,
  Directory? directory, {
  bool Function()? cancelled,
}) async {
  final relative = markdownLocalResource(target);
  if (relative == null) {
    return MarkdownAsset(target, notice: '未加载图片：仅支持当前文档目录内的本地栅格图片');
  }
  if (directory == null) {
    return MarkdownAsset(target, notice: '图片未收录，请为此图片重新选择本地文件');
  }
  if (cancelled?.call() == true) throw StateError('图片收录已取消');
  final root = p.normalize(p.absolute(directory.path));
  final path = p.joinAll([root, ...relative.split('/')]);
  if (!p.isWithin(root, path)) {
    return MarkdownAsset(target, notice: '图片路径超出所选目录');
  }
  try {
    // Refuse links in every child component, not only at the final file.
    var current = root;
    final parts = relative.split('/');
    for (var i = 0; i < parts.length; i++) {
      current = p.join(current, parts[i]);
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type !=
          (i == parts.length - 1
              ? FileSystemEntityType.file
              : FileSystemEntityType.directory)) {
        return MarkdownAsset(target, notice: '图片缺失或路径包含链接，请重新选择图片');
      }
    }
    if (cancelled?.call() == true) throw StateError('图片收录已取消');
    final file = await File(path).open();
    try {
      final length = await file.length();
      if (length < 12 || length > maxMarkdownImageBytes) {
        return MarkdownAsset(target, notice: '图片为空或超过 8 MiB，未收录');
      }
      final bytes = await file.read(maxMarkdownImageBytes + 1);
      if (bytes.length != length ||
          bytes.length > maxMarkdownImageBytes ||
          !_rasterHeader(bytes)) {
        return MarkdownAsset(target, notice: '图片格式无效或读取期间变化，未收录');
      }
      if (cancelled?.call() == true) throw StateError('图片收录已取消');
      return MarkdownAsset(
        target,
        bytes: bytes,
        sha256Hex: sha256.convert(bytes).toString(),
      );
    } finally {
      await file.close();
    }
  } on FileSystemException {
    return MarkdownAsset(target, notice: '无法读取图片，请重新选择本地文件');
  }
}
