import 'dart:io';

import 'package:pdfrx/pdfrx.dart';

import '../core/ingest_worker.dart' show ImportCancelled;

/// Precommit validation opens only the first page's native metadata. It neither
/// extracts text nor renders, indexes or performs OCR on any page.
class PdfImportValidator {
  const PdfImportValidator({this.initialize, this.openDocument});

  final Future<void> Function()? initialize;
  final Future<PdfDocument> Function(String path)? openDocument;

  Future<int> validate(File original, {bool Function()? cancelled}) async {
    void check() {
      if (cancelled?.call() == true) throw ImportCancelled();
    }

    check();
    await (initialize?.call() ?? pdfrxFlutterInitialize());
    check();
    PdfDocument? document;
    try {
      document =
          await (openDocument?.call(original.path) ??
              PdfDocument.openFile(original.path, useProgressiveLoading: true));
      check();
      if (document.pages.isEmpty) {
        throw const FormatException('PDF 没有可阅读的页面，未导入');
      }
      final first = document.pages.first;
      if (!first.isLoaded ||
          !first.width.isFinite ||
          !first.height.isFinite ||
          first.width <= 0 ||
          first.height <= 0) {
        throw const FormatException('PDF 首页无法读取或页面尺寸无效，未导入');
      }
      return document.pages.length;
    } on PdfPasswordException {
      check();
      throw const FormatException('PDF 需要密码，暂不支持导入加密文件；请先保存无密码副本');
    } on PdfException {
      check();
      throw const FormatException('PDF 已损坏或使用了不支持的格式，未导入');
    } on FileSystemException {
      check();
      throw const FormatException('无法读取 PDF 原文件，请检查文件是否完整及访问权限');
    } finally {
      // A cancellation waits for the in-flight open and this native close.
      // Only then may BookImportJob remove its owned staged original.
      await document?.dispose();
    }
  }
}
