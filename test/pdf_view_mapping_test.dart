import 'dart:convert';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/core/pdf_view_mapping.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('single-page presentation retains the original source ordinal', () {
    final scroll = PdfViewMapping(10000),
        single = PdfViewMapping(10000, singlePage: 9876);
    expect(scroll.sourceIndex(9876), 9876);
    expect(single.viewCount, 1);
    expect(single.sourceIndex(0), 9876);
    expect(single.viewIndex(9876), 0);
    expect(single.viewIndex(9875), isNull);
    expect(() => single.sourceIndex(1), throwsRangeError);
    expect(() => PdfViewMapping(10000, singlePage: 10000), throwsArgumentError);
  });
  test(
    'dense page preflight checks the selected endpoints, not whole page length',
    () {
      final page = PdfCanonicalPage(
        ordinal: 2,
        start: 1000,
        text: 'a' * 70000,
        width: 600,
        height: 800,
        rotation: 0,
      ).page;
      final selected = pdfSelectionEnvelope(page, page, 100, 106);
      expect(selected.start, 1100);
      expect(selected.end, 1107);
      expect(
        () => pdfSelectionEnvelope(page, page, 0, 32768),
        throwsRangeError,
      );
      expect(() => pdfSelectionEnvelope(page, page, 8, 7), throwsRangeError);
      expect(
        () => pdfSelectionEnvelope(page, page, -1, 0),
        throwsArgumentError,
      );
    },
  );
  test('selection spans canonical page separators and rejects empty or excessive source pages', () {
    const a = PdfIndexedPage(
      ordinal: 63,
      start: 1000,
      end: 1010,
      hash: '',
      width: 600,
      height: 800,
      rotation: 0,
    );
    const z = PdfIndexedPage(
      ordinal: 64,
      start: 1011,
      end: 1021,
      hash: '',
      width: 600,
      height: 800,
      rotation: 0,
    );
    final selected = pdfSelectionEnvelope(a, z, 8, 1);
    expect([selected.start, selected.end], [1008, 1013]);
    const distant = PdfIndexedPage(
      ordinal: 191,
      start: 11000,
      end: 11010,
      hash: '',
      width: 600,
      height: 800,
      rotation: 0,
    );
    expect(() => pdfSelectionEnvelope(a, distant, 8, 1), throwsArgumentError);
    const blank = PdfIndexedPage(
      ordinal: 64,
      start: 1011,
      end: 1011,
      hash: '',
      width: 600,
      height: 800,
      rotation: 0,
    );
    expect(() => pdfSelectionEnvelope(a, blank, 8, 0), throwsArgumentError);
  });
  test('PDF anchors roundtrip source page, surrounding whitespace, pan and custom zoom', () {
    const original = PdfPosition(
      501,
      fraction: -.01,
      xFraction: -.2,
      zoomRatio: 1.75,
    );
    final restored = PdfPosition.fromJson(
      jsonDecode(jsonEncode(original.toJson())) as Map,
    );
    expect(restored.page, 501);
    expect(restored.fraction, -.01);
    expect(restored.xFraction, -.2);
    expect(restored.zoomRatio, 1.75);
    expect(restored.validFor(1000), true);
    expect(restored.validFor(501), false);
    expect(const PdfPosition(0).zoomRatio, isNull);
    expect(const PdfPosition(0, fraction: double.nan).validFor(8), false);
    expect(const PdfPosition(0, zoomRatio: 0).validFor(8), false);
  });
  test(
    'reading options retain continuous width defaults and reject invalid modes',
    () {
      expect(PdfReadingOptions.fromJson({}), const PdfReadingOptions());
      final changed = const PdfReadingOptions().copyWith(
        mode: 'paged',
        fit: 'page',
      );
      expect(PdfReadingOptions.fromJson(changed.toJson()), changed);
      expect(
        () => PdfReadingOptions.fromJson({'mode': 'spread'}),
        throwsArgumentError,
      );
    },
  );
}
