import 'dart:typed_data';

const localFontMaxBytes = 32 * 1024 * 1024;
const localFontCollectionBytes = 256 * 1024 * 1024;
const localFontSessionBytes = 64 * 1024 * 1024;
final _fontId = RegExp(r'^local:[0-9a-f]{64}$');

bool isLocalFont(String value) => _fontId.hasMatch(value);
String localFontFamily(String id) {
  if (!isLocalFont(id)) throw ArgumentError('本地字体标识无效');
  return 'BanduLocal_${id.substring(6)}';
}

/// Structural bounds before passing user-selected SFNT data to the engine.
/// This does not certify the artistic quality or complete validity of a font.
void validateLocalFont(Uint8List bytes) {
  if (bytes.length < 12 || bytes.length > localFontMaxBytes) {
    throw const FormatException('字体文件为空、损坏或超过 32 MiB');
  }
  final data = ByteData.sublistView(bytes);
  final signature = data.getUint32(0);
  if (signature != 0x00010000 && signature != 0x4f54544f) {
    throw const FormatException('请选择 TTF 或 OTF 字体，不支持字体集合与压缩字体');
  }
  final count = data.getUint16(4), directoryEnd = 12 + data.getUint16(4) * 16;
  if (count < 1 || count > 4096 || directoryEnd > bytes.length) {
    throw const FormatException('字体目录损坏');
  }
  final tables = <int>{};
  for (var i = 0; i < count; i++) {
    final at = 12 + i * 16;
    final tag = data.getUint32(at),
        offset = data.getUint32(at + 8),
        length = data.getUint32(at + 12);
    if (!tables.add(tag) ||
        offset < directoryEnd ||
        length > bytes.length - offset ||
        offset > bytes.length) {
      throw const FormatException('字体表范围无效');
    }
  }
  // cmap, head, hhea, hmtx, maxp, name and either TrueType or CFF outlines.
  if (!tables.containsAll({
        0x636d6170,
        0x68656164,
        0x68686561,
        0x686d7478,
        0x6d617870,
        0x6e616d65,
      }) ||
      !(tables.containsAll({0x676c7966, 0x6c6f6361}) ||
          tables.contains(0x43464620) ||
          tables.contains(0x43464632))) {
    throw const FormatException('字体缺少文字映射或轮廓数据');
  }
}
