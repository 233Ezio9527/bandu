import 'dart:async';

import 'package:pdfrx/pdfrx.dart';

import '../core/pdf_view_mapping.dart';

/// One native document and all borrowed reads. Closing before loading finishes
/// still releases the eventual native handle; queued reads finish first.
class PdfDocumentSession {
  PdfDocumentSession(this.path, {this.singlePage}) {
    holding =
        Future<void>(() async {
          await ref.resolveListenable().useDocument((value) async {
            document = value;
            if (!_ready.isCompleted) _ready.complete(value);
            await _release.future;
            while (_requests.isNotEmpty) {
              await Future.wait(List.of(_requests));
            }
            await value.dispose();
            if (!identical(sourceDocument, value)) {
              await sourceDocument?.dispose();
            }
          });
          if (!_ready.isCompleted) {
            _ready.completeError(StateError('PDF 文档未能载入'));
          }
        }).catchError((Object error, StackTrace stack) {
          if (!_ready.isCompleted) _ready.completeError(error, stack);
          // The ready consumer receives this error; closing remains awaitable.
        });
  }
  final String path;
  final int? singlePage;
  late final PdfDocumentRef ref = PdfDocumentRefByLoader(
    (_) => _load(),
    autoDispose: false,
    key: PdfDocumentRefKey(path, [Object()]),
  );
  late PdfViewMapping mapping;
  PdfDocument? sourceDocument;
  PdfDocument? document;
  final _ready = Completer<PdfDocument>(), _release = Completer<void>();
  final _requests = <Future<void>>{};
  late final Future<void> holding;
  bool _closing = false;
  Future<PdfDocument> get ready => _ready.future;
  bool get hasRequests => _requests.isNotEmpty;

  Future<PdfDocument> _load() async {
    await pdfrxFlutterInitialize();
    final source = await PdfDocument.openFile(
      path,
      useProgressiveLoading: true,
    );
    sourceDocument = source;
    try {
      if (source.pages.isEmpty) throw const FormatException('PDF 没有可阅读的页面');
      final selected = singlePage?.clamp(0, source.pages.length - 1);
      mapping = PdfViewMapping(source.pages.length, singlePage: selected);
      if (selected == null) return source;
      if (!source.pages[selected].isLoaded) {
        await source.loadPagesProgressively<void>(
          startPageNumber: selected + 1,
          loadUnitDuration: Duration.zero,
          onPageLoadProgress: (_, total, data) =>
              !source.pages[selected].isLoaded,
        );
      }
      final view = await PdfDocument.createNew(
        sourceName: '$path#single-$selected',
      );
      try {
        view.pages = [source.pages[selected]];
      } catch (_) {
        await view.dispose();
        rethrow;
      }
      return view;
    } catch (_) {
      await source.dispose();
      sourceDocument = null;
      rethrow;
    }
  }

  Future<void> get idle async {
    while (_requests.isNotEmpty) {
      await Future.wait(List.of(_requests));
    }
  }

  Future<T> read<T>(Future<T> Function() action) async {
    if (_closing) throw StateError('PDF 文档已关闭');
    final done = Completer<void>();
    _requests.add(done.future);
    try {
      return await action();
    } finally {
      _requests.remove(done.future);
      done.complete();
    }
  }

  Future<void> close() {
    if (!_closing) {
      _closing = true;
      _release.complete();
    }
    return holding;
  }
}
