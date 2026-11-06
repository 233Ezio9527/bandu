import 'dart:async';

import '../core/pdf_text.dart';
import 'reader_store.dart';

/// Local indexing never sends requests or records read ranges. A canceled page
/// is either wholly committed or discarded; a later run continues its prefix.
class PdfIndexJob {
  PdfIndexJob(this.store);
  final ReaderStore store;
  bool _cancelled = false, _started = false;
  void cancel() => _cancelled = true;

  Future<PdfIndexState> run(
    int bookId,
    String source,
    PdfIndexInput input, {
    void Function(PdfIndexState)? onProgress,
  }) {
    if (_started) throw StateError('PDF 索引任务只能运行一次');
    _started = true;
    return store.withPdfIndexTask(bookId, cancel, () async {
      var state = await store.preparePdfIndex(bookId, source, input.pageCount);
      if (state.complete) return state;
      final throttle = Stopwatch()..start();
      try {
        while (state.indexed < state.pages && !_cancelled) {
          final content = await input.load(state.indexed);
          if (_cancelled) break;
          final value = PdfCanonicalPage(
            ordinal: state.indexed,
            start: state.units,
            text: content.text.trim().isEmpty ? '' : content.text,
            width: content.width,
            height: content.height,
            rotation: content.rotation,
          );
          await store.appendPdfPage(bookId, source, value);
          state = (await store.pdfIndexState(bookId))!;
          if (throttle.elapsedMilliseconds >= 100 || state.complete) {
            onProgress?.call(state);
            throttle.reset();
          }
          // Let interaction/render tasks enter PDFium's worker queue between pages.
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        if (_cancelled && !state.complete) {
          await store.pausePdfIndex(bookId);
          state = (await store.pdfIndexState(bookId))!;
          onProgress?.call(state);
        }
        return state;
      } catch (error) {
        await store.pausePdfIndex(bookId, error: '$error');
        rethrow;
      }
    });
  }
}
