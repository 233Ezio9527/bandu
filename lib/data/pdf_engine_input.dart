import 'dart:async';

import 'package:pdfrx_engine/pdfrx_engine.dart';

import '../core/pdf_text.dart';

/// Borrow a held native document for one page. Its owner controls its lifetime.
class PdfDocumentIndexInput implements PdfIndexInput {
  PdfDocumentIndexInput(this.document);
  final PdfDocument document;
  @override
  int get pageCount => document.pages.length;
  @override
  Future<PdfPageContent> load(int ordinal) async {
    if (!document.pages[ordinal].isLoaded) {
      await document.loadPagesProgressively<void>(
        startPageNumber: ordinal + 1,
        loadUnitDuration: Duration.zero,
        onPageLoadProgress: (_, total, data) =>
            !document.pages[ordinal].isLoaded,
      );
    }
    final page = document.pages[ordinal];
    if (!page.isLoaded) throw StateError('PDF 页面尚未载入');
    final text = await page.loadStructuredText();
    if (text.fullText.length != text.charRects.length) {
      throw const FormatException('PDF 字符坐标不一致，未建立不安全的引用');
    }
    return PdfPageContent(
      text.fullText,
      page.width,
      page.height,
      page.rotation.index * 90,
    );
  }
}

/// PDFium retains native resources from measured pages until document close.
/// Full scans rotate a separate bounded document so that indexing does not fill
/// the reader's long-lived native cache with every image in the book.
class PdfBatchedIndexInput implements PdfIndexInput {
  PdfBatchedIndexInput(
    this.path,
    this.pageCount, {
    this.pagesPerDocument = 64,
  }) {
    if (pageCount < 1 ||
        pageCount > 100000 ||
        pagesPerDocument < 1 ||
        pagesPerDocument > 128) {
      throw ArgumentError('PDF 索引批次配置无效');
    }
  }
  final String path;
  @override
  final int pageCount;
  final int pagesPerDocument;
  PdfDocument? _document;
  int? _batch;
  Completer<void>? _loading;
  bool _closed = false;
  Future<void>? _closing;

  @override
  Future<PdfPageContent> load(int ordinal) async {
    if (_closed || _loading != null) throw StateError('PDF 索引输入已关闭或正在读取');
    if (ordinal < 0 || ordinal >= pageCount) {
      throw RangeError.range(ordinal, 0, pageCount - 1);
    }
    final done = Completer<void>();
    _loading = done;
    try {
      final batch = ordinal ~/ pagesPerDocument;
      if (_document == null || _batch != batch) {
        await _document?.dispose();
        _document = null;
        final document = await PdfDocument.openFile(
          path,
          useProgressiveLoading: true,
        );
        if (document.pages.length != pageCount) {
          await document.dispose();
          throw StateError('PDF 页数发生变化，未继续索引');
        }
        _document = document;
        _batch = batch;
      }
      return await PdfDocumentIndexInput(_document!).load(ordinal);
    } finally {
      _loading = null;
      done.complete();
    }
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    await _loading?.future;
    await _document?.dispose();
    _document = null;
  }
}
