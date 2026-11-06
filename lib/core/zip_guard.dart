import 'dart:typed_data';

import 'package:archive/archive.dart' as zip;

/// Bound central-directory allocations before asking archive to parse entries.
int guardZipDirectory(zip.InputFileStream input, {String label = 'ZIP'}) {
  final length = input.length;
  final tailStart = (length - 65557).clamp(0, length);
  input.setPosition(tailStart);
  final tail = input.readBytes(length - tailStart).toUint8List();
  final data = ByteData.sublistView(tail);
  var found = -1;
  for (var i = tail.length - 22; i >= 0; i--) {
    if (data.getUint32(i, Endian.little) == 0x06054b50 &&
        i + 22 + data.getUint16(i + 20, Endian.little) == tail.length) {
      found = i;
      break;
    }
  }
  if (found < 0) throw FormatException('$label 文件不完整');
  var count = data.getUint16(found + 10, Endian.little);
  var size = data.getUint32(found + 12, Endian.little);
  var offset = data.getUint32(found + 16, Endian.little);
  if (data.getUint32(found + 4, Endian.little) != 0) {
    throw FormatException('$label 暂不支持分卷压缩包');
  }
  final locator = tailStart + found - 20;
  if (locator >= 0) {
    input.setPosition(locator);
    final loc = ByteData.sublistView(input.readBytes(20).toUint8List());
    if (loc.getUint32(0, Endian.little) == 0x07064b50) {
      final record = loc.getUint64(8, Endian.little);
      if (record < 0 || record > locator - 56) {
        throw FormatException('$label ZIP64 目录损坏');
      }
      input.setPosition(record);
      final rec = ByteData.sublistView(input.readBytes(56).toUint8List());
      if (rec.getUint32(0, Endian.little) != 0x06064b50 ||
          rec.getUint64(16, Endian.little) != 0) {
        throw FormatException('$label ZIP64 目录不受支持');
      }
      count = rec.getUint64(32, Endian.little);
      size = rec.getUint64(40, Endian.little);
      offset = rec.getUint64(48, Endian.little);
    }
  }
  if (count < 1 ||
      count > 100000 ||
      size < 0 ||
      size > 16 * 1024 * 1024 ||
      offset < 0 ||
      offset + size > tailStart + found) {
    throw FormatException('$label 目录损坏或超出元数据限制');
  }
  // ZipDirectory iterates by byte size, not the declared entry count. Validate
  // every record without allocating header objects, including a false count.
  var cursor = offset;
  final end = offset + size;
  for (var i = 0; i < count; i++) {
    if (cursor + 46 > end) throw FormatException('$label 目录条目不完整');
    input.setPosition(cursor);
    final entry = ByteData.sublistView(input.readBytes(46).toUint8List());
    if (entry.getUint32(0, Endian.little) != 0x02014b50) {
      throw FormatException('$label 目录条目标记错误');
    }
    cursor +=
        46 +
        entry.getUint16(28, Endian.little) +
        entry.getUint16(30, Endian.little) +
        entry.getUint16(32, Endian.little);
    if (cursor > end) throw FormatException('$label 目录条目大小错误');
  }
  if (cursor != end) throw FormatException('$label 目录数量与大小不一致');
  input.setPosition(0);
  return offset;
}
