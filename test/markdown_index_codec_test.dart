import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/markdown_index_codec.dart';
import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:flutter_test/flutter_test.dart';

String compact(Map<String, Object> value) =>
    'md2:${base64Encode(ZLibEncoder(level: 1).convert(utf8.encode(jsonEncode(value))))}';

void main() {
  test('dense markup is compact while source ranges, image references and styles stay identical', () {
    final text =
        '# 河岸\n\n![插图](river.png)\n\n${'🦊**等候**旅人，*仍需观察*。\n\n' * 128}';
    const base = 20000000;
    final overlay = MarkdownPresentation().add(text, base),
        encoded = encodeMarkdownIndex(
          MarkdownPresentation().add(text, base),
          base,
        );
    final decoded = decodeMarkdownIndex(
      encoded,
      from: base,
      to: base + text.length,
    );
    expect(decoded.toJson(), overlay.toJson());
    expect(
      utf8.encode(encoded).length,
      lessThan(utf8.encode(jsonEncode(overlay.toJson())).length ~/ 5),
    );
    final bold = decoded.runs
        .where((r) => r.style.bold && r.style.scale == 1)
        .toList();
    expect(bold, hasLength(128));
    expect(
      text.substring(bold.first.start - base, bold.first.end - base),
      '等候',
    );
    expect(identical(bold[0].style, bold[1].style), isTrue);
    expect(decoded.images.single.target, 'river.png');
  });
  test('legacy plain JSON preserves absolute UTF-16 coordinates', () {
    const text = '🦊**银狐**\n';
    final before = MarkdownPresentation().add(text, 1234);
    final decoded = decodeMarkdownIndex(
      jsonEncode(before.toJson()),
      from: 1234,
      to: 1234 + text.length,
    );
    expect(decoded.toJson(), before.toJson());
    expect(decoded.runs.single.start, 1238);
    expect(decoded.runs.single.end, 1240);
  });
  test('an independent relative-coordinate vector restores its declared absolute range', () {
    final data = compact({
      's': [const EpubStyle(bold: true).encode()],
      'r': [
        [6, 2, 0],
      ],
      'h': [
        [4, 2],
        [8, 2],
      ],
      'i': <Object>[],
    });
    final decoded = decodeMarkdownIndex(data, from: 100, to: 112);
    expect([decoded.runs.single.start, decoded.runs.single.end], [106, 108]);
    expect(decoded.syntax.map((r) => [r.start, r.end]), [
      [104, 106],
      [108, 110],
    ]);
  });
  test('compressed expansion is rejected by the decoder output bound', () {
    final bomb =
        'md2:${base64Encode(ZLibEncoder(level: 9).convert(utf8.encode(' ' * (maxMarkdownIndexBytes * 3))))}';
    expect(
      () => decodeMarkdownIndex(bomb, from: 0, to: 1),
      throwsFormatException,
    );
  });
  test('invalid base64, compressed bytes and oversized storage fail before presentation', () {
    for (final data in [
      'md2:?',
      'md2:${base64Encode([0, 1, 2, 3])}',
      ' ' * (maxMarkdownIndexBytes + 1),
    ]) {
      expect(
        () => decodeMarkdownIndex(data, from: 0, to: 1),
        throwsFormatException,
      );
    }
  });
  test(
    'unknown palette references and invalid relative coordinates are rejected',
    () {
      for (final run in [
        [0, 1, 1],
        [-1, 1, 0],
        [0, 0, 0],
        [9, 2, 0],
      ]) {
        final data = compact({
          's': [const EpubStyle().encode()],
          'r': [run],
          'h': <Object>[],
          'i': <Object>[],
        });
        expect(
          () => decodeMarkdownIndex(data, from: 100, to: 110),
          throwsFormatException,
        );
      }
    },
  );
  test('per-block palette and entry counts stay bounded', () {
    for (final oversizedStyles in [true, false]) {
      final data = compact({
        's': List.filled(oversizedStyles ? 257 : 1, const EpubStyle().encode()),
        'r': oversizedStyles ? <Object>[] : List.filled(4097, [0, 1, 0]),
        'h': <Object>[],
        'i': <Object>[],
      });
      expect(
        () => decodeMarkdownIndex(data, from: 0, to: 4096),
        throwsFormatException,
      );
    }
  });
  test('empty overlays and empty source blocks round trip', () {
    const empty = MarkdownOverlay([], [], []);
    expect(
      decodeMarkdownIndex(
        encodeMarkdownIndex(empty, 0),
        from: 0,
        to: 0,
      ).toJson(),
      empty.toJson(),
    );
  });
}
