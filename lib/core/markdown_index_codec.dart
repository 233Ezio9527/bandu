import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'epub_presentation.dart';
import 'markdown_presentation.dart';
import 'read_scope.dart';

const maxMarkdownIndexBytes = 256 * 1024;
const _prefix = 'md2:';

class _BoundedBytes implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> value) {
    if (bytes.length + value.length > maxMarkdownIndexBytes) {
      throw const FormatException('Markdown index expands beyond its bound');
    }
    bytes.add(value);
  }

  @override
  void close() {}
}

/// Coordinates are relative to one bounded source block. Repeated styles are
/// interned once, then compressed. No source text is stored in this overlay.
String encodeMarkdownIndex(MarkdownOverlay overlay, int base) {
  final styles = <String>[], ids = <String, int>{};
  final runs = <List<int>>[];
  for (final run in overlay.runs) {
    if (run.image != null || run.document != null) {
      throw const FormatException('Unexpected Markdown style resource');
    }
    final style = run.style.encode();
    final id = ids.putIfAbsent(style, () {
      styles.add(style);
      return styles.length - 1;
    });
    runs.add([run.start - base, run.end - run.start, id]);
  }
  if (styles.length > 256 ||
      runs.length > 4096 ||
      overlay.syntax.length > 4096 ||
      overlay.images.length > 4096 ||
      overlay.blocks.length > 4096 ||
      overlay.blocks.fold<int>(0, (n, b) => n + b.cells.length) > 4096) {
    throw const FormatException('Markdown index has too many entries');
  }
  final bytes = utf8.encode(
    jsonEncode({
      's': styles,
      'r': runs,
      'h': [
        for (final range in overlay.syntax)
          [range.start - base, range.end - range.start],
      ],
      'i': [
        for (final image in overlay.images)
          [
            image.start - base,
            image.end - image.start,
            image.target,
            image.alt,
          ],
      ],
      'b': [for (final block in overlay.blocks) block.toRow(base: base)],
    }),
  );
  if (bytes.length > maxMarkdownIndexBytes) {
    throw const FormatException('Markdown index is too large');
  }
  return _prefix + base64Encode(ZLibEncoder(level: 1).convert(bytes));
}

/// Legacy plain JSON stays readable, including while a paused conversion has
/// published only some compact rows. Decoder output is capped before storage.
MarkdownOverlay decodeMarkdownIndex(
  String value, {
  required int from,
  required int to,
}) {
  if (value.length > maxMarkdownIndexBytes ||
      from < 0 ||
      to < from ||
      to - from > 65536) {
    throw const FormatException(
      'Markdown index or source block is out of bounds',
    );
  }
  if (!value.startsWith(_prefix)) {
    return MarkdownOverlay.fromJson(
      jsonDecode(value) as Map<String, dynamic>,
      from: from,
      to: to,
    );
  }
  final compressed = base64Decode(value.substring(_prefix.length));
  final output = _BoundedBytes();
  final sink = ZLibDecoder().startChunkedConversion(output);
  try {
    for (var at = 0; at < compressed.length; at += 256) {
      sink.add(
        Uint8List.sublistView(
          compressed,
          at,
          (at + 256).clamp(0, compressed.length),
        ),
      );
    }
    sink.close();
  } catch (_) {
    try {
      sink.close();
    } catch (_) {
      /* Preserve the original bounded failure. */
    }
    rethrow;
  }
  final json =
      jsonDecode(utf8.decode(output.bytes.takeBytes())) as Map<String, dynamic>;
  final rawStyles = json['s'] as List,
      rawRuns = json['r'] as List,
      rawHidden = json['h'] as List,
      rawImages = json['i'] as List,
      rawBlocks = json['b'] as List? ?? const [];
  if (rawStyles.length > 256 ||
      rawRuns.length > 4096 ||
      rawHidden.length > 4096 ||
      rawImages.length > 4096 ||
      rawBlocks.length > 4096) {
    throw const FormatException('Markdown index has too many entries');
  }
  final styles = [
    for (final value in rawStyles) EpubStyle.decode(value as String),
  ];
  (int, int) range(List entry) {
    final a = entry[0] as int, length = entry[1] as int;
    if (a < 0 || length < 1 || a > to - from || length > to - from - a) {
      throw const FormatException('Markdown index is outside its source block');
    }
    return (from + a, from + a + length);
  }

  final blocks = [
    for (final raw in rawBlocks)
      MarkdownBlock.fromRow(raw as List, from: from, to: to, base: from),
  ];
  if (blocks.fold<int>(0, (n, b) => n + b.cells.length) > 4096) {
    throw const FormatException('Markdown cells exceed the bounded block');
  }
  return MarkdownOverlay(
    [
      for (final raw in rawRuns)
        (() {
          final entry = raw as List;
          final (a, b) = range(entry);
          final id = entry[2] as int;
          if (id < 0 || id >= styles.length) {
            throw const FormatException('Unknown Markdown style');
          }
          return EpubRun(a, b, styles[id]);
        })(),
    ],
    [
      for (final raw in rawHidden)
        (() {
          final (a, b) = range(raw as List);
          return SourceRange(a, b);
        })(),
    ],
    [
      for (final raw in rawImages)
        (() {
          final entry = raw as List;
          final (a, b) = range(entry);
          final target = entry[2] as String, alt = entry[3] as String;
          if (target.length > 4096 || alt.length > 4096) {
            throw const FormatException('Markdown image reference is too long');
          }
          return MarkdownImageRef(a, b, target, alt);
        })(),
    ],
    blocks: blocks,
  );
}
