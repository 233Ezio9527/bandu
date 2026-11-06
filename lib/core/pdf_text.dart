import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'text_blocks.dart';

const pdfTextAlgorithm = 'pdfrx-engine-0.6.1-structured-v1';
const maxPdfTextPageUnits = 262144;

/// Positions belong to extracted, immutable structured text, never to a fake
/// page-number stride. Blank/scanned pages consume no text coordinates.
class PdfIndexedPage {
  const PdfIndexedPage({
    required this.ordinal,
    required this.start,
    required this.end,
    required this.hash,
    required this.width,
    required this.height,
    required this.rotation,
  });
  final int ordinal, start, end, rotation;
  final String hash;
  final double width, height;
  bool get hasText => end > start;
  int get unitEnd => hasText ? end + 1 : end;
}

class PdfCanonicalPage {
  PdfCanonicalPage({
    required int ordinal,
    required int start,
    required this.text,
    required double width,
    required double height,
    required int rotation,
  }) {
    if (ordinal < 0 ||
        start < 0 ||
        !width.isFinite ||
        !height.isFinite ||
        width <= 0 ||
        height <= 0 ||
        width > 200000 ||
        height > 200000 ||
        ![0, 90, 180, 270].contains(rotation) ||
        text.length > maxPdfTextPageUnits ||
        text.contains('\u0000')) {
      throw const FormatException('PDF 页面的文字或尺寸超出本地索引范围');
    }
    final visible = text.trim().isNotEmpty;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (++i >= text.length ||
            text.codeUnitAt(i) < 0xdc00 ||
            text.codeUnitAt(i) > 0xdfff) {
          throw const FormatException('PDF 文字包含不完整的 Unicode 字符');
        }
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        throw const FormatException('PDF 文字包含不完整的 Unicode 字符');
      }
    }
    if (!visible && text.isNotEmpty) throw const FormatException('空白页应使用空文字');
    page = PdfIndexedPage(
      ordinal: ordinal,
      start: start,
      end: start + text.length,
      hash: pdfTextHash(text),
      width: width,
      height: height,
      rotation: rotation,
    );
  }
  final String text;
  late final PdfIndexedPage page;
  String get canonical => text.isEmpty ? '' : '$text\n';
  List<TextBlock> blocks(int ordinal) {
    final assembler = BlockAssembler();
    return [
      for (final block in [...assembler.add(canonical), ...assembler.finish()])
        TextBlock(
          ordinal + block.ordinal,
          page.start + block.start,
          block.text,
        ),
    ];
  }
}

String pdfTextHash(String text) => sha256.convert(utf8.encode(text)).toString();

class PdfIndexState {
  const PdfIndexState(
    this.pages,
    this.indexed,
    this.units,
    this.blocks,
    this.status,
    this.algorithm,
    this.source,
    this.error,
  );
  final int pages, indexed, units, blocks;
  final String status, algorithm, source, error;
  bool get complete => indexed == pages && status == 'complete';
}

class PdfPageContent {
  const PdfPageContent(this.text, this.width, this.height, this.rotation);
  final String text;
  final double width, height;
  final int rotation;
}

abstract interface class PdfIndexInput {
  int get pageCount;
  Future<PdfPageContent> load(int ordinal);
}
