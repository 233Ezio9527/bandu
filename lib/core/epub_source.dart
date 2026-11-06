import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as zip;
import 'package:characters/characters.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml_events.dart';
import 'package:xml/xml.dart' show XmlDefaultEntityMapping;

import 'epub_presentation.dart';
import 'epub_navigation.dart';

class ChapterEntry {
  const ChapterEntry(
    this.title,
    this.path,
    this.start,
    this.end, {
    this.ordinal = 0,
  });
  final String title;
  final String path;
  final int start;
  final int end;
  final int ordinal;
}

class EpubAuxiliaryNote {
  const EpubAuxiliaryNote(this.text, {this.truncated = false});
  final String text;
  final bool truncated;
}

/// Reads only the package metadata and spine XHTML. No extraction, WebView,
/// external resources, scripts, or whole-chapter strings are involved.
class EpubSource {
  EpubSource(
    this.path, {
    this.capturePresentation = false,
    this.captureNavigation = false,
  });
  final String path;
  final bool capturePresentation;
  final bool captureNavigation;
  final presentation = <EpubRun>[];
  final anchors = <EpubAnchor>[];
  final links = <EpubLink>[];
  final navigation = <EpubNavEntry>[];
  String navigationNotice = '';
  final chapters = <ChapterEntry>[];
  int compressedRead = 0;
  int compressedTotal = 0;
  int units = 0;
  final _files = <String, zip.ZipFileHeader>{};

  Stream<String> read() async* {
    final input = zip.InputFileStream(path, bufferSize: 65536);
    var hasLocalImage = false;
    try {
      _preflight(input);
      final directory = zip.ZipDirectory()..read(input);
      if (directory.fileHeaders.isEmpty ||
          directory.fileHeaders.length > 100000) {
        throw const FormatException('EPUB 文件目录为空或过大');
      }
      for (final header in directory.fileHeaders) {
        final name = header.filename;
        if (name.length > 4096 ||
            name.contains('\\') ||
            name.startsWith('/') ||
            name.contains(':') ||
            name.split('/').any((s) => s == '..' || s == '.')) {
          throw const FormatException('EPUB 包含不安全的资源路径');
        }
        if (_files.containsKey(name)) {
          throw const FormatException('EPUB 包含重复资源路径');
        }
        _files[name] = header;
      }
      String? package;
      await for (final event in _events(
        'META-INF/container.xml',
        metadata: true,
      )) {
        if (event is XmlStartElementEvent &&
            event.localName == 'rootfile' &&
            package == null) {
          package = _attribute(event, 'full-path');
        }
      }
      if (package == null) throw const FormatException('找不到 EPUB 主文档');
      final packagePath = _resolve('', package);
      final manifest = <String, (String, String)>{};
      final spine = <String>[];
      String? navId, ncxId, fallbackNcxId;
      var inManifest = false;
      var inSpine = false;
      var fixedLayout = false;
      var layoutValue = '';
      await for (final event in _events(packagePath, metadata: true)) {
        if (event is XmlStartElementEvent) {
          final name = event.localName;
          if (name == 'manifest') inManifest = true;
          if (name == 'spine') {
            inSpine = true;
            ncxId = _attribute(event, 'toc');
          }
          if (name == 'meta' &&
              _attribute(event, 'property') == 'rendition:layout') {
            // Text is checked below, while the meta element is open.
            fixedLayout = true;
            layoutValue = '';
          }
          if (inManifest && name == 'item') {
            final id = _attribute(event, 'id');
            final href = _attribute(event, 'href');
            if (id == null || href == null || manifest.containsKey(id)) {
              throw const FormatException('EPUB 资源清单不完整或重复');
            }
            manifest[id] = (
              _resolve(packagePath, href),
              _attribute(event, 'media-type') ?? '',
            );
            if ((_attribute(event, 'properties') ?? '')
                .split(RegExp(r'\s+'))
                .contains('nav')) {
              navId ??= id;
            }
            if (_attribute(event, 'media-type') == 'application/x-dtbncx+xml') {
              fallbackNcxId ??= id;
            }
          }
          if (inSpine && name == 'itemref') {
            final id = _attribute(event, 'idref');
            if (id == null) throw const FormatException('EPUB 阅读顺序缺少资源标识');
            spine.add(id);
          }
          if (event.isSelfClosing) {
            if (name == 'manifest') inManifest = false;
            if (name == 'spine') inSpine = false;
            if (name == 'meta') fixedLayout = false;
          }
        } else if (event is XmlTextEvent && fixedLayout) {
          layoutValue += event.value;
          if (layoutValue.length > 256) {
            throw const FormatException('EPUB 布局声明过长');
          }
        } else if (event is XmlEndElementEvent) {
          if (event.localName == 'manifest') inManifest = false;
          if (event.localName == 'spine') inSpine = false;
          if (event.localName == 'meta') {
            if (fixedLayout && layoutValue.trim() == 'pre-paginated') {
              throw const FormatException('本轮 EPUB 支持可重排文字书，固定版式请先使用 PDF');
            }
            fixedLayout = false;
          }
        }
      }
      if (spine.isEmpty) throw const FormatException('EPUB 没有可用的阅读顺序');
      if (captureNavigation) {
        for (final id in [navId, ncxId ?? fallbackNcxId]) {
          if (id == null || !manifest.containsKey(id)) continue;
          final item = manifest[id]!;
          try {
            final parsed = await parseEpubNavigation(
              _events(item.$1, metadata: true),
              item.$1,
              ncx: item.$2 == 'application/x-dtbncx+xml',
            );
            if (parsed.isNotEmpty) {
              navigation.addAll(parsed);
              navigationNotice = '';
              break;
            }
          } on FormatException {
            navigationNotice = '书籍目录无法完整读取，已保留正文标题目录。';
          }
        }
      }
      final paths = <String>[];
      final seen = <String>{};
      for (final id in spine) {
        final item = manifest[id];
        if (item == null || item.$2 != 'application/xhtml+xml') {
          throw const FormatException('EPUB 阅读顺序包含暂不支持的正文格式');
        }
        if (!seen.add(item.$1)) throw const FormatException('EPUB 阅读顺序重复');
        final header = _require(item.$1);
        paths.add(item.$1);
        compressedTotal += header.compressedSize;
      }
      final stylesheets = <String, (EpubCss, int)>{};
      var stylesheetBytes = 0;
      for (final resource in paths) {
        final start = units;
        final normalizer = _XhtmlText();
        final collector = captureNavigation
            ? EpubLinkCollector(resource, anchors, links)
            : null;
        if (captureNavigation) {
          anchors.add(EpubAnchor(EpubTarget(resource), start));
        }
        final css = EpubCss();
        final ancestors = <EpubElement>[];
        var inBody = false;
        var inStyle = false;
        var inlineCss = '';
        final headings = <(String, int)>[];
        String? headingTag;
        var headingText = '';
        int? headingOffset;
        await for (final event in _events(resource)) {
          if (event is XmlStartElementEvent &&
              (event.localName == 'h1' || event.localName == 'h2') &&
              !event.isSelfClosing) {
            headingTag = event.localName;
            headingText = '';
            headingOffset = null;
          }
          if (headingTag != null &&
              event is XmlTextEvent &&
              headingText.length < 200) {
            headingText += event.value.substring(
              0,
              (200 - headingText.length).clamp(0, event.value.length),
            );
          }
          // SVG image pages can have no canonical text. Verify a local resource
          // independently of presentation capture, without inventing text markers.
          if (event is XmlStartElementEvent &&
              normalizer.visibleBody &&
              (event.localName == 'image' || event.localName == 'img')) {
            final href = _attribute(
              event,
              event.localName == 'img' ? 'src' : 'href',
            );
            if (href != null) {
              try {
                hasLocalImage =
                    hasLocalImage ||
                    _files.containsKey(_resolve(resource, href));
              } on FormatException {
                // Invalid/external resources cannot make an empty book readable.
              }
            }
          }
          String? image;
          var style = ancestors.isEmpty
              ? const EpubStyle()
              : ancestors.last.style;
          if (capturePresentation) {
            if (event is XmlStartElementEvent) {
              final tag = event.localName.toLowerCase();
              if (!inBody &&
                  tag == 'link' &&
                  (_attribute(event, 'rel') ?? '')
                      .split(' ')
                      .contains('stylesheet')) {
                final href = _attribute(event, 'href');
                if (href != null) {
                  final cssPath = _resolve(resource, href);
                  var sheet = stylesheets[cssPath];
                  if (sheet == null) {
                    final text = await _cssText(cssPath);
                    final parsed = EpubCss()..add(text);
                    sheet = (parsed, text.length * 2 + parsed.ruleCount * 256);
                    while (stylesheets.isNotEmpty &&
                        stylesheetBytes + sheet.$2 > 4 * 1024 * 1024) {
                      stylesheetBytes -= stylesheets
                          .remove(stylesheets.keys.first)!
                          .$2;
                    }
                    stylesheets[cssPath] = sheet;
                    stylesheetBytes += sheet.$2;
                  }
                  css.append(sheet.$1);
                }
              }
              if (!inBody && tag == 'style') inStyle = true;
              if (tag == 'body') inBody = true;
              if (inBody) {
                final id = _attribute(event, 'id') ?? '';
                final classes = (_attribute(event, 'class') ?? '')
                    .split(RegExp(r'\s+'))
                    .toSet();
                style = css.compute(
                  tag,
                  id,
                  classes,
                  _attribute(event, 'style') ?? '',
                  ancestors,
                );
                if (!event.isSelfClosing) {
                  ancestors.add(EpubElement(tag, id, classes, style));
                }
                if (tag == 'img' || tag == 'image') {
                  final href = _attribute(event, tag == 'img' ? 'src' : 'href');
                  if (href != null) {
                    try {
                      image = _resolve(resource, href);
                    } on FormatException {
                      image = '!unsupported-image';
                    }
                  }
                }
              }
            } else if (event is XmlTextEvent && inStyle) {
              inlineCss += event.value;
              if (inlineCss.length > 1024 * 1024) {
                throw const FormatException('EPUB 内嵌样式过大');
              }
            } else if (event is XmlEndElementEvent) {
              if (event.localName == 'style' && inStyle) {
                css.add(inlineCss);
                inlineCss = '';
                inStyle = false;
              }
            }
          }
          final text = normalizer.add(event);
          collector?.add(
            event,
            offset: units,
            text: text,
            visible: normalizer.visibleBody,
            pending: normalizer.pendingUnits,
            prefix: normalizer.emittedPrefixUnits,
          );
          if (headingTag != null &&
              headingOffset == null &&
              text.trim().isNotEmpty) {
            headingOffset =
                units + RegExp(r'^[ \t\r\n]*').firstMatch(text)!.end;
          }
          if (event is XmlEndElementEvent && event.localName == headingTag) {
            if (headingOffset != null && headingText.trim().isNotEmpty) {
              if (headings.length >= 20000) {
                throw const FormatException('EPUB 章节超过 20000 个');
              }
              headings.add((headingText.trim(), headingOffset));
            }
            headingTag = null;
          }
          if (capturePresentation && (text.isNotEmpty || image != null)) {
            // Separators belong to the text preceding an image. Only replace
            // the canonical image marker itself, never its leading whitespace.
            final marker = image != null && text.isNotEmpty
                ? text.indexOf('[图片')
                : -1;
            if (marker > 0) {
              presentation.add(EpubRun(units, units + marker, style));
            }
            presentation.add(
              EpubRun(
                units + (marker > 0 ? marker : 0),
                units + text.length,
                style,
                image: image,
                document: resource,
              ),
            );
          }
          if (text.isNotEmpty) {
            units += text.length;
            yield text;
          } else if (presentation.length + anchors.length + links.length >=
              256) {
            yield '';
          }
          if (capturePresentation && event is XmlEndElementEvent && inBody) {
            if (ancestors.isNotEmpty) ancestors.removeLast();
            if (event.localName == 'body') inBody = false;
          }
        }
        final ending = normalizer.finish();
        units += ending.length;
        if (ending.isNotEmpty) yield ending;
        if (headings.isEmpty) {
          chapters.add(
            ChapterEntry(
              normalizer.title.isEmpty
                  ? '正文 ${chapters.length + 1}'
                  : normalizer.title,
              resource,
              start,
              units,
            ),
          );
        } else {
          if (headings.first.$2 > start) {
            chapters.add(
              ChapterEntry(
                '正文 ${chapters.length + 1}',
                resource,
                start,
                headings.first.$2,
              ),
            );
          }
          for (var i = 0; i < headings.length; i++) {
            chapters.add(
              ChapterEntry(
                headings[i].$1,
                resource,
                headings[i].$2,
                i + 1 < headings.length ? headings[i + 1].$2 : units,
              ),
            );
          }
        }
        if (chapters.length > 20000) {
          throw const FormatException('EPUB 章节超过 20000 个');
        }
      }
      if (units == 0 && !hasLocalImage) {
        throw const FormatException('EPUB 未提取到文字正文或可读取的本地图片');
      }
    } finally {
      input.closeSync();
      _files.clear();
    }
  }

  Future<String> _cssText(String resource) async {
    final result = StringBuffer();
    await for (final text in _bytes(
      resource,
      metadata: true,
    ).transform(utf8.decoder)) {
      result.write(text);
      if (result.length > 1024 * 1024) {
        throw const FormatException('EPUB 样式表过大');
      }
    }
    return result.toString();
  }

  /// Explicit-click auxiliary XHTML reader. Never appends to canonical source,
  /// follows another link, loads resources, or grants AI/read permissions.
  /// Call on an isolate; even a small target in a large document remains bounded.
  static Future<EpubAuxiliaryNote?> readAuxiliaryNote(
    String path,
    EpubTarget target, {
    int maxUnits = 32768,
  }) async {
    final resource = target.document;
    if (maxUnits < 1 ||
        maxUnits > 65536 ||
        resource.isEmpty ||
        resource.length > 4096 ||
        resource.startsWith('/') ||
        resource.split('/').any((s) => s == '.' || s == '..') ||
        RegExp(r'[\\:\x00-\x1f\x7f]').hasMatch(resource) ||
        target.fragment.length > 1024 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(target.fragment)) {
      throw const FormatException('不支持的书内注释位置');
    }
    final input = zip.InputFileStream(path, bufferSize: 65536),
        source = EpubSource(path);
    try {
      _preflight(input);
      final directory = zip.ZipDirectory()..read(input);
      void index(String name) {
        final matches = directory.fileHeaders
            .where((h) => h.filename == name)
            .toList();
        if (matches.isEmpty) throw const FormatException('EPUB 缺少注释所需资源');
        if (matches.length != 1) throw const FormatException('EPUB 包含重复资源路径');
        source._files[name] = matches.single;
      }

      index('META-INF/container.xml');
      String? package;
      await for (final event in source._events(
        'META-INF/container.xml',
        metadata: true,
      )) {
        if (event is XmlStartElementEvent &&
            event.localName == 'rootfile' &&
            package == null) {
          package = _attribute(event, 'full-path');
        }
      }
      if (package == null) throw const FormatException('找不到 EPUB 主文档');
      final packagePath = _resolve('', package);
      index(packagePath);
      var inManifest = false, declared = false;
      await for (final event in source._events(packagePath, metadata: true)) {
        if (event is XmlStartElementEvent) {
          if (event.localName == 'manifest') inManifest = true;
          if (inManifest &&
              event.localName == 'item' &&
              _attribute(event, 'media-type') == 'application/xhtml+xml') {
            final href = _attribute(event, 'href');
            if (href != null && _resolve(packagePath, href) == resource) {
              declared = true;
            }
          }
        } else if (event is XmlEndElementEvent &&
            event.localName == 'manifest') {
          inManifest = false;
        }
      }
      if (!declared) throw const FormatException('该书内目标不是可阅读的注释文档');
      if (!directory.fileHeaders.any((h) => h.filename == resource)) {
        return null;
      }
      index(resource);
      if (source._require(resource).uncompressedSize > 2 * 1024 * 1024) {
        throw const FormatException('附属注释文档超过 2 MiB，暂不展开');
      }
      final normalizer = _XhtmlText(), buffer = StringBuffer();
      var depth = 0,
          units = 0,
          found = false,
          active = false,
          truncated = false;
      int? selectedDepth;
      await for (final event in source._events(resource)) {
        final at = depth;
        final text = normalizer.add(event);
        if (event is XmlStartElementEvent) {
          if (!event.isSelfClosing) depth++;
          if (!found &&
              normalizer.visibleBody &&
              (target.fragment.isEmpty
                  ? event.localName == 'body'
                  : (_attribute(event, 'id') == target.fragment ||
                        _attribute(event, 'name') == target.fragment))) {
            found = true;
            active = true;
            selectedDepth = event.isSelfClosing ? null : at;
          }
        }
        if (active && text.isNotEmpty) {
          // Retain bounded lookahead so graphemes crossing XML text events are
          // segmented together. A pathological long final cluster is excluded.
          final keep = (maxUnits + 4096 - units).clamp(0, text.length);
          buffer.write(text.substring(0, keep));
          units += keep;
          if (keep < text.length) truncated = true;
        }
        if (event is XmlEndElementEvent) {
          depth--;
          if (active && selectedDepth == depth) active = false;
        } else if (event is XmlStartElementEvent &&
            event.isSelfClosing &&
            active &&
            selectedDepth == null) {
          active = false;
        }
      }
      if (!found) return null;
      final result = StringBuffer();
      var emitted = 0;
      for (final grapheme in buffer.toString().characters) {
        if (emitted + grapheme.length > maxUnits) {
          truncated = true;
          break;
        }
        result.write(grapheme);
        emitted += grapheme.length;
      }
      return EpubAuxiliaryNote(result.toString().trim(), truncated: truncated);
    } finally {
      input.closeSync();
    }
  }

  /// Extract just one requested local image, on a worker isolate. The archive
  /// and inflated bytes are never retained in Flutter's widget tree.
  static Future<void> extractImage(
    String path,
    String resource,
    String target,
  ) async {
    final source = EpubSource(path);
    final input = zip.InputFileStream(path, bufferSize: 65536);
    final output = File('$target.partial');
    IOSink? sink;
    try {
      _preflight(input);
      final directory = zip.ZipDirectory()..read(input);
      for (final header in directory.fileHeaders) {
        if (header.filename == resource) {
          if (source._files.containsKey(resource)) {
            throw const FormatException('重复图片资源');
          }
          source._files[resource] = header;
        }
      }
      if (_resolve('', resource) != resource ||
          !RegExp(
            r'\.(png|jpe?g|gif|webp|bmp)$',
            caseSensitive: false,
          ).hasMatch(resource)) {
        throw const FormatException('暂不支持该图片格式或路径');
      }
      if (source._require(resource).uncompressedSize > 32 * 1024 * 1024) {
        throw const FormatException('单张 EPUB 图片超过 32 MiB');
      }
      await File(target).parent.create(recursive: true);
      sink = output.openWrite();
      await for (final bytes in source._bytes(resource, metadata: false)) {
        sink.add(bytes);
        await sink.flush();
      }
      await sink.close();
      sink = null;
      await output.rename(target);
    } finally {
      await sink?.close();
      input.closeSync();
      if (await output.exists()) await output.delete();
    }
  }

  zip.ZipFileHeader _require(String resource) {
    final header = _files[resource];
    if (header == null || header.file == null || resource.endsWith('/')) {
      throw FormatException('EPUB 缺少资源：$resource');
    }
    if (header.generalPurposeBitFlag & 1 != 0 || header.file!.flags & 1 != 0) {
      throw const FormatException('本轮不支持加密 EPUB');
    }
    if (header.compressionMethod != 0 && header.compressionMethod != 8) {
      throw const FormatException('EPUB 使用了不支持的压缩格式');
    }
    return header;
  }

  Stream<XmlEvent> _events(String resource, {bool metadata = false}) async* {
    final guard = _XmlGuard();
    var depth = 0;
    final source = _bytes(resource, metadata: metadata)
        .transform(utf8.decoder)
        .map((text) {
          guard.check(text);
          return text;
        })
        .toXmlEvents(
          validateNesting: true,
          validateDocument: true,
          entityMapping: metadata
              ? const XmlDefaultEntityMapping.xml()
              : const XmlDefaultEntityMapping.html(),
        );
    await for (final events in source) {
      for (final event in events) {
        if (event is XmlStartElementEvent && !event.isSelfClosing) depth++;
        if (event is XmlEndElementEvent) depth--;
        if (depth > 256) throw const FormatException('EPUB XML 嵌套过深');
        yield event;
      }
    }
  }

  Stream<List<int>> _bytes(String resource, {required bool metadata}) async* {
    final header = _require(resource);
    final raw = header.file!.getStream(decompress: false).subset(position: 0);
    Stream<List<int>> compressed() async* {
      while (!raw.isEOS) {
        final data = raw.readBytes(4096).toUint8List();
        if (!metadata) compressedRead += data.length;
        yield data;
        await Future<void>.delayed(Duration.zero);
      }
    }

    final Stream<List<int>> decoded = header.compressionMethod == 8
        ? compressed().transform(ZLibDecoder(raw: true))
        : compressed();
    var length = 0;
    var crc = 0;
    await for (final data in decoded) {
      length += data.length;
      if (length > header.uncompressedSize ||
          (metadata && length > 16 * 1024 * 1024)) {
        throw const FormatException('EPUB 资源大小异常或元数据过大');
      }
      crc = zip.getCrc32(data, crc);
      for (var i = 0; i < data.length; i += 16384) {
        yield Uint8List.sublistView(
          data is Uint8List ? data : Uint8List.fromList(data),
          i,
          (i + 16384).clamp(0, data.length),
        );
      }
    }
    if (length != header.uncompressedSize || crc != header.crc32) {
      throw FormatException('EPUB 资源校验失败：$resource');
    }
  }

  static String? _attribute(XmlStartElementEvent event, String name) {
    for (final attribute in event.attributes) {
      if (attribute.localName == name) return attribute.value;
    }
    return null;
  }

  static String _resolve(String base, String href) {
    final uri = Uri.parse(href);
    if (uri.hasScheme || uri.hasAuthority || uri.hasQuery) {
      throw const FormatException('EPUB 资源必须位于书籍内部');
    }
    final decoded = Uri.decodeComponent(uri.path);
    if (decoded.contains('\\') ||
        decoded.contains(':') ||
        decoded.contains('\u0000') ||
        decoded.startsWith('/')) {
      throw const FormatException('EPUB 资源路径不合法');
    }
    final resolved = p.posix.normalize(
      p.posix.join(p.posix.dirname(base), decoded),
    );
    if (resolved == '..' || resolved.startsWith('../') || resolved == '.') {
      throw const FormatException('EPUB 资源路径超出书籍范围');
    }
    return resolved;
  }

  /// Bound directory allocations before the archive library parses headers.
  /// ZIP64 is accepted, with the same metadata resource limits as ordinary ZIP.
  static void _preflight(zip.InputFileStream input) {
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
    if (found < 0) throw const FormatException('EPUB ZIP 文件不完整');
    var count = data.getUint16(found + 10, Endian.little);
    var size = data.getUint32(found + 12, Endian.little);
    var offset = data.getUint32(found + 16, Endian.little);
    if (data.getUint32(found + 4, Endian.little) != 0) {
      throw const FormatException('本轮不支持分卷 EPUB');
    }
    final locator = tailStart + found - 20;
    if (locator >= 0) {
      input.setPosition(locator);
      final loc = ByteData.sublistView(input.readBytes(20).toUint8List());
      if (loc.getUint32(0, Endian.little) == 0x07064b50) {
        final record = loc.getUint64(8, Endian.little);
        if (record > locator - 56) {
          throw const FormatException('EPUB ZIP64 目录损坏');
        }
        input.setPosition(record);
        final rec = ByteData.sublistView(input.readBytes(56).toUint8List());
        if (rec.getUint32(0, Endian.little) != 0x06064b50 ||
            rec.getUint64(16, Endian.little) != 0) {
          throw const FormatException('EPUB ZIP64 目录不受支持');
        }
        count = rec.getUint64(32, Endian.little);
        size = rec.getUint64(40, Endian.little);
        offset = rec.getUint64(48, Endian.little);
      }
    }
    if (count < 1 ||
        count > 100000 ||
        size > 16 * 1024 * 1024 ||
        offset < 0 ||
        offset + size > tailStart + found) {
      throw const FormatException('EPUB 目录损坏或超出本轮元数据限制');
    }
    input.setPosition(0);
  }
}

/// XML's event decoder can retain an unfinished token. Bound those tokens,
/// while permitting arbitrarily long ordinary text without newlines.
class _XmlGuard {
  String _prefix = '';
  String _suffix = '';
  String? _quote;
  int _length = 0;
  int _entity = 0;
  void check(String text) {
    for (final code in text.codeUnits) {
      if (_length == 0) {
        if (code == 60) {
          _length = 1;
          _prefix = '<';
          _suffix = '<';
        }
        if (code == 38) {
          _entity = 1;
        } else if (_entity > 0) {
          _entity++;
        }
        if (code == 59 || code == 60) _entity = 0;
        if (_entity > 1024) throw const FormatException('EPUB XML 实体过长');
        continue;
      }
      final c = String.fromCharCode(code);
      if (++_length > 65536) throw const FormatException('EPUB XML 标记过长');
      if (_prefix.length < 10) _prefix += c;
      if (_prefix.startsWith('<!DOCTYPE') && code == 91) {
        throw const FormatException('本轮 EPUB 不支持自定义 DTD 实体');
      }
      _suffix = '$_suffix$c';
      if (_suffix.length > 3) _suffix = _suffix.substring(_suffix.length - 3);
      if (_prefix.startsWith('<!--')) {
        if (_suffix == '-->') _length = 0;
      } else if (_prefix.startsWith('<![CDATA[')) {
        if (_suffix == ']]>') _length = 0;
      } else if (_quote != null) {
        if (c == _quote) _quote = null;
      } else if (c == '"' || c == "'") {
        _quote = c;
      } else if (c == '>') {
        _length = 0;
      }
    }
  }
}

class _XhtmlText {
  static const _blocks = {
    'p',
    'div',
    'section',
    'article',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'li',
    'blockquote',
    'pre',
    'tr',
    'hr',
  };
  static const _hidden = {'script', 'style', 'head', 'noscript'};
  int _body = 0;
  int _skip = 0;
  int _heading = 0;
  int _pre = 0;
  bool _emitted = false;
  String _pending = '';
  String title = '';
  bool _titleDone = false;
  int emittedPrefixUnits = 0;
  int get pendingUnits => _pending.length;
  bool get visibleBody => _body > 0 && _skip == 0;

  String add(XmlEvent event) {
    emittedPrefixUnits = 0;
    if (event is XmlStartElementEvent) {
      final name = event.localName;
      if (name == 'body') _body++;
      if (_skip > 0 || _hidden.contains(name)) {
        if (!event.isSelfClosing) _skip++;
        return '';
      }
      if (_body == 0) return '';
      if (name == 'h1' || name == 'h2') {
        if (!_titleDone) _heading++;
      }
      if (name == 'pre') _pre++;
      if (_blocks.contains(name) || name == 'br') _break();
      if (name == 'img') {
        final alt = EpubSource._attribute(event, 'alt');
        return _text(alt == null || alt.isEmpty ? '[图片]' : '[图片：$alt]');
      }
      if (event.isSelfClosing) return _end(name);
    } else if (event is XmlEndElementEvent) {
      return _end(event.localName);
    } else if (_body > 0 && _skip == 0) {
      if (event is XmlTextEvent) return _text(event.value);
      if (event is XmlCDATAEvent) return _text(event.value);
    }
    return '';
  }

  String _end(String name) {
    if (_skip > 0) {
      _skip--;
      return '';
    }
    if (_body == 0) return '';
    if (_blocks.contains(name)) _break();
    if ((name == 'h1' || name == 'h2') && _heading > 0) {
      _heading--;
      _titleDone = title.trim().isNotEmpty;
      title = title.trim();
    }
    if (name == 'pre' && _pre > 0) _pre--;
    if (name == 'body') _body--;
    return '';
  }

  void _break() {
    if (_emitted) _pending = '\n\n';
  }

  String _text(String value) {
    if (_heading > 0 && title.length < 200) {
      title += value.substring(0, (200 - title.length).clamp(0, value.length));
    }
    if (value.isEmpty) return '';
    if (_pre > 0) {
      emittedPrefixUnits = _pending.length;
      final result = '$_pending$value';
      _pending = '';
      _emitted = true;
      return result;
    }
    final normalized = value.replaceAll(RegExp(r'[ \t\r\n]+'), ' ');
    final leading = normalized.startsWith(' ');
    final trailing = normalized.endsWith(' ');
    final content = normalized.substring(
      leading ? 1 : 0,
      (normalized.length - (trailing ? 1 : 0)).clamp(
        leading ? 1 : 0,
        normalized.length,
      ),
    );
    if (leading && _emitted && _pending.isEmpty) _pending = ' ';
    if (content.isEmpty) return '';
    emittedPrefixUnits = _pending.length;
    final result = '$_pending$content';
    _pending = trailing ? ' ' : '';
    _emitted = true;
    return result;
  }

  String finish() => _emitted ? '\n\n' : '';
}
