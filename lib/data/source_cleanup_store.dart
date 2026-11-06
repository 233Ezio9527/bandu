part of 'reader_store.dart';

extension SourceCleanupStore on ReaderStore {
  /// Wait outside the cleanup write transaction. PDF extraction is cancellable;
  /// recall and Markdown finish their existing bounded work before mutation.
  Future<void> waitForSourceCleanup(
    int bookId, {
    bool Function()? cancelled,
  }) async {
    _pdfCancels[bookId]?.call();
    while (true) {
      if (cancelled?.call() == true) {
        throw StateError('旧来源清理已取消');
      }
      final work = <Future<void>>[
        if (_recallJobs[bookId] case final job?) _settleForClose(job),
        if (_markdownJobs[bookId] case final job?) _settleForClose(job),
        if (_pdfJobs[bookId] case final job?) _settleForClose(job),
      ];
      if (work.isEmpty) {
        return;
      }
      // Let a foreground cancellation stop waiting without abandoning the
      // task owner's cleanup or creating an unhandled asynchronous error.
      await Future.any([
        Future.wait(work),
        Future<void>.delayed(const Duration(milliseconds: 50)),
      ]);
    }
  }

  /// The caller owns the write transaction and inserts the durable source
  /// removal marker after this completes. Read evidence is intentionally kept.
  Future<void> clearSourcePayload(
    int bookId, {
    void Function()? checkCancelled,
  }) async {
    while (true) {
      checkCancelled?.call();
      final rows = await customSelect(
        'SELECT id,body FROM recall_chunks WHERE book_id=? ORDER BY id LIMIT 64',
        variables: [Variable(bookId)],
      ).get();
      if (rows.isEmpty) {
        break;
      }
      for (final row in rows) {
        checkCancelled?.call();
        await _dropRecallChunk(row);
      }
    }
    for (final table in removedSourcePayloadTables) {
      checkCancelled?.call();
      await customStatement('DELETE FROM $table WHERE book_id=?', [bookId]);
    }
  }
}
