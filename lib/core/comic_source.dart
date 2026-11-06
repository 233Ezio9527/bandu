import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as zip;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'zip_guard.dart';

const comicImageExtensions = ['.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp'];
const maxComicImageBytes = 32 * 1024 * 1024;

class ComicPageRef {
  const ComicPageRef({
    required this.ordinal,
    required this.name,
    required this.headerOffset,
    required this.dataOffset,
    required this.compressedBytes,
    required this.bytes,
    required this.crc32,
    required this.method,
    required this.flags,
    required this.nameHash,
  });
  final int ordinal,
      headerOffset,
      dataOffset,
      compressedBytes,
      bytes,
      crc32,
      method,
      flags;
  final String name, nameHash;
  List<Object> toRow() => [
    ordinal,
    name,
    headerOffset,
    dataOffset,
    compressedBytes,
    bytes,
    crc32,
    method,
    flags,
    nameHash,
  ];
  factory ComicPageRef.fromRow(List<dynamic> r) => ComicPageRef(
    ordinal: r[0] as int,
    name: r[1] as String,
    headerOffset: r[2] as int,
    dataOffset: r[3] as int,
    compressedBytes: r[4] as int,
    bytes: r[5] as int,
    crc32: r[6] as int,
    method: r[7] as int,
    flags: r[8] as int,
    nameHash: r[9] as String,
  );
}

/// Compare numeric runs without parsing machine-sized integers; stable on both OSes.
int naturalPageCompare(String a, String b) {
  final aa = RegExp(r'[0-9]+|[^0-9]+')
      .allMatches(a.toLowerCase())
      .map((m) => m[0]!)
      .toList();
  final bb = RegExp(r'[0-9]+|[^0-9]+')
      .allMatches(b.toLowerCase())
      .map((m) => m[0]!)
      .toList();
  for (var i = 0; i < aa.length && i < bb.length; i++) {
    final x = aa[i], y = bb[i];
    int compare;
    if (x.codeUnitAt(0) >= 48 &&
        x.codeUnitAt(0) <= 57 &&
        y.codeUnitAt(0) >= 48 &&
        y.codeUnitAt(0) <= 57) {
      final xx = x.replaceFirst(RegExp(r'^0+'), ''),
          yy = y.replaceFirst(RegExp(r'^0+'), '');
      compare = xx.length.compareTo(yy.length);
      if (compare == 0) compare = xx.compareTo(yy);
      if (compare == 0) compare = x.length.compareTo(y.length);
    } else {
      compare = x.compareTo(y);
    }
    if (compare != 0) return compare;
  }
  final count = aa.length.compareTo(bb.length);
  return count == 0 ? a.compareTo(b) : count;
}

bool _safeResource(String name) =>
    name.isNotEmpty &&
    name.length <= 4096 &&
    !name.startsWith('/') &&
    !name.contains('\\') &&
    !name.contains(':') &&
    !RegExp(r'[\x00-\x1f]').hasMatch(name) &&
    name
        .split('/')
        .where((s) => s.isNotEmpty)
        .every((s) => s != '.' && s != '..');

bool comicImageName(String name) =>
    comicImageExtensions.contains(p.posix.extension(name).toLowerCase()) &&
    name
        .split('/')
        .every((part) => !part.startsWith('.') && part != '__MACOSX');

/// Directory only: never inflate every image to import a comic. Run off the UI isolate.
List<ComicPageRef> scanComicArchive(String path) {
  final input = zip.InputFileStream(path, bufferSize: 65536);
  try {
    final centralOffset = guardZipDirectory(input, label: '漫画压缩包');
    final length = input.length;
    final directory = zip.ZipDirectory()..read(input);
    final seen = <String>{};
    final headers = <zip.ZipFileHeader>[];
    for (final header in directory.fileHeaders) {
      final name = header.filename;
      if (!_safeResource(name) || !seen.add(name)) {
        throw const FormatException('压缩包资源路径不安全或重复');
      }
      if (name.endsWith('/') || !comicImageName(name)) continue;
      if (header.diskNumberStart != 0 ||
          header.generalPurposeBitFlag & 1 != 0 ||
          ![0, 8].contains(header.compressionMethod) ||
          (header.externalFileAttributes >> 16) & 0xf000 == 0xa000) {
        throw const FormatException('漫画含加密、链接或不支持的压缩图片');
      }
      if (header.uncompressedSize < 0 || header.compressedSize < 0) {
        throw const FormatException('漫画图片为空或大小异常');
      }
      headers.add(header);
    }
    if (headers.isEmpty) throw const FormatException('没有找到可阅读的图片');
    headers.sort((a, b) => naturalPageCompare(a.filename, b.filename));
    final result = <ComicPageRef>[];
    for (final h in headers) {
      if (h.localHeaderOffset < 0 || h.localHeaderOffset + 30 > length) {
        throw const FormatException('图片目录偏移无效');
      }
      input.setPosition(h.localHeaderOffset);
      final local = ByteData.sublistView(input.readBytes(30).toUint8List());
      if (local.getUint32(0, Endian.little) != 0x04034b50 ||
          local.getUint16(6, Endian.little) != h.generalPurposeBitFlag ||
          local.getUint16(8, Endian.little) != h.compressionMethod) {
        throw const FormatException('图片目录与本地文件头不一致');
      }
      final nameLength = local.getUint16(26, Endian.little),
          extraLength = local.getUint16(28, Endian.little);
      final start = h.localHeaderOffset + 30 + nameLength + extraLength;
      if (nameLength > 16384 ||
          start > length ||
          start + h.compressedSize > centralOffset) {
        throw const FormatException('图片数据范围无效');
      }
      final rawName = input.readBytes(nameLength).toUint8List();
      result.add(
        ComicPageRef(
          ordinal: result.length,
          name: h.filename,
          headerOffset: h.localHeaderOffset,
          dataOffset: start,
          compressedBytes: h.compressedSize,
          bytes: h.uncompressedSize,
          crc32: h.crc32,
          method: h.compressionMethod,
          flags: h.generalPurposeBitFlag,
          nameHash: sha256.convert(rawName).toString(),
        ),
      );
    }
    return result;
  } finally {
    input.closeSync();
  }
}

/// Open one indexed image directly. No repeated central-directory allocation.
Future<void> extractComicPage(
  String source,
  ComicPageRef page,
  String target,
) async {
  if (page.bytes < 1 ||
      page.bytes > maxComicImageBytes ||
      page.compressedBytes < 1 ||
      ![0, 8].contains(page.method) ||
      page.flags & 1 != 0 ||
      page.headerOffset < 0 ||
      page.dataOffset <= page.headerOffset ||
      !comicImageName(page.name)) {
    throw const FormatException('此页过大或图片索引无效；原始压缩包仍保留');
  }
  final file = File(source), header = await File(source).open();
  try {
    final length = await header.length();
    if (page.dataOffset + page.compressedBytes > length) {
      throw const FormatException('原始漫画不完整');
    }
    await header.setPosition(page.headerOffset);
    final raw = await header.read(30);
    if (raw.length != 30) throw const FormatException('图片头不完整');
    final local = ByteData.sublistView(raw);
    final n = local.getUint16(26, Endian.little),
        extra = local.getUint16(28, Endian.little);
    if (local.getUint32(0, Endian.little) != 0x04034b50 ||
        n > 16384 ||
        local.getUint16(6, Endian.little) != page.flags ||
        local.getUint16(8, Endian.little) != page.method ||
        page.headerOffset + 30 + n + extra != page.dataOffset ||
        sha256.convert(await header.read(n)).toString() != page.nameHash) {
      throw const FormatException('漫画来源或图片索引已变化');
    }
  } finally {
    await header.close();
  }
  final partial = File('$target.partial');
  await partial.parent.create(recursive: true);
  await partial.create(exclusive: true);
  IOSink? sink;
  try {
    sink = partial.openWrite();
    Stream<List<int>> chunks() async* {
      await for (final data in file.openRead(
        page.dataOffset,
        page.dataOffset + page.compressedBytes,
      )) {
        for (var i = 0; i < data.length; i += 4096) {
          yield Uint8List.sublistView(
            data is Uint8List ? data : Uint8List.fromList(data),
            i,
            (i + 4096).clamp(0, data.length),
          );
        }
      }
    }

    final decoded = page.method == 8
        ? chunks().transform(ZLibDecoder(raw: true))
        : chunks();
    var size = 0, crc = 0;
    await for (final data in decoded) {
      size += data.length;
      if (size > page.bytes) throw const FormatException('漫画图片解压大小不符');
      crc = zip.getCrc32(data, crc);
      sink.add(data);
      await sink.flush();
    }
    if (size != page.bytes || crc != page.crc32) {
      throw const FormatException('漫画图片校验失败');
    }
    await sink.close();
    sink = null;
    await partial.rename(target);
  } finally {
    await sink?.close();
    if (await partial.exists()) await partial.delete();
  }
}

Future<List<ComicPageRef>> indexComicArchive(String path) =>
    Isolate.run(() => scanComicArchive(path));

Future<void> extractComicPageInWorker(
  String source,
  ComicPageRef page,
  String target,
) => Isolate.run(() => extractComicPage(source, page, target));
