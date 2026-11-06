import 'dart:io';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'file_pdf_stream.dart';

class ReportPdfSection {
  const ReportPdfSection(
    this.heading,
    this.body, {
    this.references = const [],
    this.inferred = false,
  });
  final String heading, body;
  final List<String> references;
  final bool inferred;
}

class ReportPdfMetadata {
  const ReportPdfMetadata(
    this.title,
    this.bookTitle, {
    this.subtitle = '',
    this.containsSpoilers = false,
    this.scopeNote,
  });
  final String title, bookTitle, subtitle;
  final bool containsSpoilers;
  final String? scopeNote;
}

class ReportPdfResult {
  const ReportPdfResult(this.path, this.pages, this.bytes);
  final String path;
  final int pages, bytes;
}

/// Run in an export isolate. Font bytes are loaded only when an export starts;
/// normal reading does not register or parse the bundled CJK export font.
Future<ReportPdfResult> writeReportPdf(
  File destination,
  Uint8List fontBytes,
  ReportPdfMetadata metadata,
  Iterable<ReportPdfSection> sections, {
  int maxPages = 2000,
  bool Function()? cancelled,
}) async {
  _text(metadata.title, 200);
  _text(metadata.bookTitle, 200);
  _text(metadata.subtitle, 400, empty: true);
  if (metadata.scopeNote != null) _text(metadata.scopeNote!, 120);
  if (maxPages < 1 || maxPages > 2000 || fontBytes.length > 32 * 1024 * 1024) {
    throw ArgumentError('PDF 导出资源参数无效');
  }
  final iterator = sections.iterator;
  if (!iterator.moveNext()) throw StateError('没有可导出的报告内容');
  final document = pw.Document(
    title: metadata.title,
    author: '伴读',
    subject: metadata.bookTitle,
    creator: '伴读 · 结构化报告导出',
    compress: true,
  );
  final font = pw.Font.ttf(ByteData.sublistView(fontBytes));
  final face = font.getFont(pw.Context(document: document.document));
  String checked(String text) {
    final normalized = text.replaceAll(RegExp('[\u2010-\u2015\u2212]'), '-');
    final missing = <int>{};
    for (final rune in normalized.runes) {
      if (![9, 10, 13].contains(rune) && !face.isRuneSupported(rune)) {
        missing.add(rune);
      }
      if (missing.length >= 12) break;
    }
    if (missing.isNotEmpty) {
      throw FormatException(
        '导出字体暂缺字符 ${missing.map((r) => 'U+${r.toRadixString(16).toUpperCase()}').join('、')}；可先导出 Markdown',
      );
    }
    return normalized;
  }

  final title = checked(metadata.title),
      book = checked(metadata.bookTitle),
      subtitle = checked(metadata.subtitle),
      scopeNote = checked(
        metadata.scopeNote ??
            (metadata.containsSpoilers ? '含后文资料' : '按所选阅读范围生成'),
      );
  FilePdfStream? output;
  var owned = false, first = true;
  try {
    output = FilePdfStream.create(destination, cancelled: cancelled);
    owned = true;
    var more = true;
    while (more) {
      // Bound each layout batch while letting short sections share a page.
      final blocks = <pw.Widget>[];
      for (var item = 0; item < 16; item++) {
        if (cancelled?.call() == true) throw StateError('PDF 导出已取消');
        final section = iterator.current;
        _text(section.heading, 120);
        _text(section.body, 12000);
        if (section.references.length > 32) {
          throw const FormatException('单节报告出处过多');
        }
        for (final ref in section.references) {
          _text(ref, 120);
        }
        final heading = checked(section.heading),
            body = checked(section.body),
            references = checked(section.references.join('；'));
        blocks.addAll([
          pw.NewPage(freeSpace: 100),
          pw.Text(
            '$heading${section.inferred ? '（分析／推测）' : ''}',
            style: const pw.TextStyle(fontSize: 16),
          ),
          pw.SizedBox(height: 10),
          pw.Text(
            body,
            overflow: pw.TextOverflow.span,
            style: const pw.TextStyle(fontSize: 11.5, lineSpacing: 5),
          ),
          if (references.isNotEmpty) ...[
            pw.SizedBox(height: 8),
            pw.Text(
              '原文依据：$references',
              overflow: pw.TextOverflow.span,
              style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700),
            ),
          ],
          pw.SizedBox(height: 20),
        ]);
        more = iterator.moveNext();
        if (!more) break;
      }
      final opening = first;
      first = false;
      document.addPage(
        pw.MultiPage(
          pageFormat: PdfPageFormat.a4,
          margin: const pw.EdgeInsets.fromLTRB(42, 44, 42, 42),
          maxPages: maxPages,
          theme: pw.ThemeData.withFont(
            base: font,
            bold: font,
            italic: font,
            boldItalic: font,
          ),
          header: (context) => pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 10),
            child: pw.Text(
              '伴读 / $book',
              style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey600),
            ),
          ),
          footer: (context) => pw.Padding(
            padding: const pw.EdgeInsets.only(top: 10),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  scopeNote,
                  style: const pw.TextStyle(
                    fontSize: 9,
                    color: PdfColors.grey600,
                  ),
                ),
                pw.Text(
                  '第 ${context.pageNumber} 页',
                  style: const pw.TextStyle(
                    fontSize: 9,
                    color: PdfColors.grey600,
                  ),
                ),
              ],
            ),
          ),
          build: (context) => [
            if (opening) ...[
              pw.Text(title, style: const pw.TextStyle(fontSize: 23)),
              pw.SizedBox(height: 8),
              if (subtitle.isNotEmpty)
                pw.Text(
                  subtitle,
                  style: const pw.TextStyle(
                    fontSize: 10,
                    color: PdfColors.grey700,
                  ),
                ),
              pw.SizedBox(height: 12),
              pw.Text(
                'AI 分析可能误读。原文出处用于核对，不代表所有推断已经证实。',
                style: const pw.TextStyle(
                  fontSize: 10,
                  color: PdfColors.grey700,
                ),
              ),
              pw.Divider(color: PdfColors.grey400),
              pw.SizedBox(height: 12),
            ],
            ...blocks,
          ],
        ),
      );
      if (document.document.pdfPageList.pages.length > maxPages) {
        throw StateError('报告超过本次 PDF 页数预算，请分段导出或选择 Markdown');
      }
      await Future<void>.delayed(Duration.zero);
    }
    await document.write(output, enableEventLoopBalancing: true);
    output.close();
    output = null;
    return ReportPdfResult(
      destination.path,
      document.document.pdfPageList.pages.length,
      await destination.length(),
    );
  } catch (error, stack) {
    try {
      output?.close();
    } catch (_) {
      /* Preserve the original export failure. */
    }
    output = null;
    if (owned && await destination.exists()) await destination.delete();
    Error.throwWithStackTrace(error, stack);
  } finally {
    output?.close();
  }
}

void _text(String value, int maximum, {bool empty = false}) {
  if (value.length > maximum ||
      (!empty && value.trim().isEmpty) ||
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(value)) {
    throw const FormatException('报告文字为空、过长或包含无效控制字符');
  }
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= value.length ||
          value.codeUnitAt(i) < 0xdc00 ||
          value.codeUnitAt(i) > 0xdfff) {
        throw const FormatException('报告文字包含无效组合字符');
      }
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      throw const FormatException('报告文字包含无效组合字符');
    }
  }
}
