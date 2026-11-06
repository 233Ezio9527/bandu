import 'dart:io';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../core/ingest_worker.dart';
import '../core/source_fingerprint.dart';
import '../core/text_encoding.dart';
import 'reader_store.dart';

class OriginalIdentityIssue {
  const OriginalIdentityIssue(this.bookId, this.title, this.reason);
  final int bookId;
  final String title, reason;
}

class OriginalIdentityProgress {
  const OriginalIdentityProgress(
    this.done,
    this.total,
    this.title,
    this.bytesRead,
    this.totalBytes,
  );
  final int done, total, bytesRead, totalBytes;
  final String title;
}

/// Only visits regular managed originals inside the supplied library root.
/// Old text indexes are checked against their canonical body in bounded pages.
/// Legacy formats without a verifiable canonical byte mapping are left alone.
class OriginalIdentity {
  OriginalIdentity(this.store, this.originals);
  final ReaderStore store;
  final Directory originals;

  Future<bool> _managed(String path) async {
    final logical = p.normalize(p.absolute(originals.path));
    if (!p.isWithin(logical, p.normalize(p.absolute(path))) ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      return false;
    }
    final root = await originals.resolveSymbolicLinks(),
        file = await File(path).resolveSymbolicLinks();
    return p.isWithin(root, file);
  }

  /// Verify a previously recorded immutable source in the managed originals.
  /// A current hash alone does not manufacture an identity for an unverified
  /// legacy index; that remains the explicit legacy verification workflow.
  Future<void> verifyKnown(
    OriginalFingerprintEntry expected, {
    bool Function()? cancelled,
    void Function(int)? onProgress,
  }) async {
    await store.requireSourceAvailable(expected.bookId);
    if (cancelled?.call() == true) throw ImportCancelled();
    final row = await store
        .customSelect(
          'SELECT path,state FROM books WHERE id=?',
          variables: [Variable(expected.bookId)],
        )
        .getSingleOrNull();
    final current = await store.originalFingerprint(expected.bookId);
    if (row == null ||
        row.read<String>('state') != 'ready' ||
        current == null ||
        current.format != expected.format ||
        current.fingerprint != expected.fingerprint) {
      throw StateError('原书身份已变化，未发布更新');
    }
    final path = row.read<String>('path');
    if (!await _managed(path) || sourceFormatForName(path) != expected.format) {
      throw StateError('原书不在托管书库内，或原文件已缺失');
    }
    final actual = await fingerprintLocalFile(
      File(path),
      cancelled: cancelled,
      onProgress: onProgress,
    );
    if (actual != expected.fingerprint) throw StateError('原书内容与记录的版本不一致，未发布更新');
    final after = await store
        .customSelect(
          'SELECT path,state FROM books WHERE id=?',
          variables: [Variable(expected.bookId)],
        )
        .getSingleOrNull();
    if (after == null ||
        after.read<String>('path') != path ||
        after.read<String>('state') != 'ready') {
      throw StateError('核验期间书籍状态发生变化，未发布更新');
    }
  }

  Future<int> fillLegacy({
    bool Function()? cancelled,
    void Function(OriginalIdentityProgress)? onProgress,
    void Function(OriginalIdentityIssue)? onUnavailable,
    String? matchingFormat,
    SourceFingerprint? matchingFingerprint,
  }) async {
    if ((matchingFormat == null) != (matchingFingerprint == null)) {
      throw ArgumentError('候选格式和文件指纹必须同时提供');
    }
    final total = (await store.customSelect(
      '''SELECT count(*) n FROM books b LEFT JOIN original_fingerprints f ON f.book_id=b.id
      WHERE f.book_id IS NULL AND b.state='ready' ''',
    ).getSingle()).read<int>('n');
    var cursor = 0, done = 0, unavailable = 0;
    while (true) {
      if (cancelled?.call() == true) throw ImportCancelled();
      final rows = await store
          .customSelect(
            '''SELECT b.id,b.path,b.title FROM books b LEFT JOIN original_fingerprints f ON f.book_id=b.id
        WHERE f.book_id IS NULL AND b.state='ready' AND b.id>? ORDER BY b.id LIMIT 20''',
            variables: [Variable(cursor)],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        if (cancelled?.call() == true) throw ImportCancelled();
        cursor = row.read<int>('id');
        final path = row.read<String>('path'),
            format = sourceFormatForName(path),
            title = row.read<String>('title');
        void reject(String reason) {
          unavailable++;
          onUnavailable?.call(OriginalIdentityIssue(cursor, title, reason));
        }

        try {
          if (matchingFormat != null && format != matchingFormat) continue;
          if (format == null || !await _managed(path)) {
            reject('原文件格式未知、缺失，或不在托管书库内');
            continue;
          }
          final size = await File(path).length();
          if (matchingFingerprint != null &&
              size != matchingFingerprint.bytes) {
            continue;
          }
          if (format != 'txt' && format != 'md') {
            // A hash taken now cannot prove that old image/layout/page indexes
            // were produced from these bytes. Never bind an unverified source.
            reject('旧 EPUB、PDF 或漫画暂不能自动核对旧索引');
            continue;
          }
          if (matchingFingerprint != null) {
            final raw = await fingerprintLocalFile(
              File(path),
              cancelled: cancelled,
              onProgress: (bytes) => onProgress?.call(
                OriginalIdentityProgress(done, total, title, bytes, size),
              ),
            );
            if (raw != matchingFingerprint) continue;
          }
          final fingerprint = await _verifiedTextFingerprint(
            cursor,
            File(path),
            cancelled: cancelled,
            onProgress: matchingFingerprint != null
                ? null
                : (bytes) => onProgress?.call(
                    OriginalIdentityProgress(done, total, title, bytes, size),
                  ),
          );
          if (matchingFingerprint != null &&
              fingerprint != matchingFingerprint) {
            throw StateError('候选原文件在核对期间发生变化');
          }
          // Earlier releases never recorded the selected filename; do not
          // invent it from the random managed-copy name or editable book title.
          await store.saveOriginalFingerprint(cursor, '', format, fingerprint);
        } on ImportCancelled {
          rethrow;
        } on FileSystemException {
          reject('原文件无法读取');
        } on StateError {
          reject('原文件与保存的正文不同，或检查期间发生变化');
        } on FormatException {
          reject('旧书编码信息或原文件编码无法核验');
        } finally {
          done++;
          onProgress?.call(OriginalIdentityProgress(done, total, title, 0, 0));
        }
      }
    }
    return unavailable;
  }

  /// Compare decoded UTF-16 units with the stored unfiltered canonical body.
  /// No whole-book string, parser, presentation rewrite or AI task is created.
  Future<SourceFingerprint> _verifiedTextFingerprint(
    int bookId,
    File file, {
    bool Function()? cancelled,
    void Function(int)? onProgress,
  }) async {
    void checkCancelled() {
      if (cancelled?.call() == true) throw ImportCancelled();
    }

    final stored = SourceFingerprintBuilder();
    var ordinal = 0, offset = 0;
    while (true) {
      checkCancelled();
      final rows = await store
          .customSelect(
            'SELECT ordinal,start,body FROM blocks WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT 32',
            variables: [Variable(bookId), Variable(ordinal)],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        final text = row.read<String>('body');
        if (row.read<int>('ordinal') != ordinal ||
            row.read<int>('start') != offset) {
          throw StateError('旧书正文坐标不完整，未绑定原文件');
        }
        _addUnits(stored, text);
        ordinal++;
        offset += text.length;
      }
    }
    final book = await store
        .customSelect(
          'SELECT units,blocks FROM books WHERE id=?',
          variables: [Variable(bookId)],
        )
        .getSingle();
    if (book.read<int>('units') != offset ||
        book.read<int>('blocks') != ordinal) {
      throw StateError('旧书正文不完整，未绑定原文件');
    }
    var encoding = TextEncoding.utf8;
    final options = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(bookId)],
        )
        .getSingleOrNull();
    if (options != null) {
      final config = jsonDecode(options.read<String>('config'));
      if (config is! Map) throw const FormatException('旧书编码设置无效');
      final name = config['importEncoding'];
      if (name != null) {
        final matches = TextEncoding.values.where((e) => e.name == name);
        if (matches.length != 1) throw const FormatException('旧书编码未知');
        encoding = matches.single;
      }
    }
    final before = await file.stat();
    final raw = SourceFingerprintBuilder(),
        decoded = SourceFingerprintBuilder();
    var rawBytes = 0;
    Stream<List<int>> chunks() async* {
      final input = await file.open();
      try {
        while (true) {
          checkCancelled();
          final chunk = await input.read(65536);
          if (chunk.isEmpty) break;
          raw.add(chunk);
          onProgress?.call(rawBytes += chunk.length);
          yield chunk;
        }
      } finally {
        await input.close();
      }
    }

    var first = true;
    await for (var text in chunks().transform(decoderFor(encoding))) {
      checkCancelled();
      if (first) {
        if (text.startsWith('\uFEFF')) text = text.substring(1);
        first = false;
      }
      _addUnits(decoded, text);
    }
    checkCancelled();
    final after = await file.stat(), fingerprint = raw.finish();
    if (before.size != after.size ||
        before.modified != after.modified ||
        fingerprint.bytes != after.size ||
        stored.finish() != decoded.finish()) {
      throw StateError('原文件与旧书正文不一致，未绑定阅读记录');
    }
    return fingerprint;
  }

  static void _addUnits(SourceFingerprintBuilder builder, String text) {
    final bytes = Uint8List(text.length * 2);
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      bytes[i * 2] = unit & 255;
      bytes[i * 2 + 1] = unit >> 8;
    }
    builder.add(bytes);
  }

  Future<DuplicateOriginal?> verifiedDuplicate(
    String format,
    SourceFingerprint fingerprint, {
    bool Function()? cancelled,
  }) async {
    var cursor = 0;
    var afterTrashed = false;
    while (true) {
      if (cancelled?.call() == true) throw ImportCancelled();
      final candidate = await store.duplicateOriginal(
        format,
        fingerprint,
        afterBookId: cursor,
        afterTrashed: afterTrashed,
      );
      if (candidate == null) return null;
      cursor = candidate.book.id;
      afterTrashed = candidate.trashed;
      try {
        await store.requireSourceAvailable(candidate.book.id);
        if (!await _managed(candidate.book.path) ||
            sourceFormatForName(candidate.book.path) != format) {
          continue;
        }
        final actual = await fingerprintLocalFile(
          File(candidate.book.path),
          cancelled: cancelled,
        );
        if (actual == fingerprint) {
          await store.requireSourceAvailable(candidate.book.id);
          return candidate;
        }
      } on ImportCancelled {
        rethrow;
      } on FileSystemException {
        /* Leave the old identity unchanged. */
      } on StateError {
        /* A changed original cannot silently inherit its index. */
      }
    }
  }
}
