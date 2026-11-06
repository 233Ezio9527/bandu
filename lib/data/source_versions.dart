import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../core/ingest_worker.dart';
import '../core/source_fingerprint.dart';
import 'original_identity.dart';
import 'reader_store.dart';
import 'shelf_repository.dart';

class SourceVersionCandidate {
  const SourceVersionCandidate(this.book, this.version, this.fingerprint);
  final BookEntry book;
  final BookVersionInfo version;
  final OriginalFingerprintEntry? fingerprint;
  bool get verifiable => fingerprint != null;
}

class SourceVerificationProgress {
  const SourceVerificationProgress(
    this.bookId,
    this.incoming,
    this.bytes,
    this.total,
  );
  final int bookId, bytes, total;
  final bool incoming;
}

/// Bounded discovery and managed-file verification; publication changes only
/// relationships and copied preferences, never the old canonical source rows.
class SourceVersions {
  SourceVersions(this.store, this.originals);
  final ReaderStore store;
  final Directory originals;

  Future<List<SourceVersionCandidate>> candidates(
    String name,
    SourceFingerprint incoming, {
    int? beforeBookId,
  }) async {
    final format = sourceFormatForName(name);
    if (format == null ||
        name.length > 1024 ||
        beforeBookId != null && beforeBookId < 1) {
      throw ArgumentError('更新候选参数无效');
    }
    final kind = format == 'pdf'
        ? 'pdf'
        : format == 'comic'
        ? 'comic'
        : 'text';
    final filename = p.basename(name), title = p.basenameWithoutExtension(name);
    final alternatives = [
      for (final ext
          in kind == 'text'
              ? ['txt', 'md', 'epub']
              : kind == 'comic'
              ? ['zip', 'cbz']
              : ['pdf'])
        '$title.$ext',
    ];
    final rows = await store
        .customSelect(
          '''SELECT b.* FROM books b
      LEFT JOIN book_library m ON m.book_id=b.id LEFT JOIN original_fingerprints f ON f.book_id=b.id
      LEFT JOIN book_versions v ON v.book_id=b.id LEFT JOIN book_families family ON family.id=v.family_id
      WHERE b.state='ready' AND b.kind=? AND COALESCE(m.trashed,0)=0
      AND (v.book_id IS NULL OR family.current_book_id=b.id)
      AND (b.title=? COLLATE NOCASE OR f.name=? COLLATE NOCASE OR f.name COLLATE NOCASE IN (${List.filled(alternatives.length, '?').join(',')}))
      AND (f.book_id IS NULL OR f.format<>? OR f.bytes<>? OR f.sha256<>?)
      ${beforeBookId == null ? '' : 'AND b.id<?'} ORDER BY b.id DESC LIMIT 20''',
          variables: [
            Variable(kind),
            Variable(title),
            Variable(filename),
            ...alternatives.map(Variable.new),
            Variable(format),
            Variable(incoming.bytes),
            Variable(incoming.sha256),
            if (beforeBookId != null) Variable(beforeBookId),
          ],
        )
        .get();
    final result = <SourceVersionCandidate>[];
    for (final row in rows) {
      final id = row.read<int>('id'),
          version = await store.bookVersion(row.read<int>('id'));
      if (!version.isCurrent) continue;
      result.add(
        SourceVersionCandidate(
          BookEntry(
            id,
            row.read<String>('title'),
            row.read<String>('path'),
            row.read<int>('units'),
            row.read<int>('blocks'),
            row.read<String>('state'),
            row.read<String>('kind'),
          ),
          version,
          await store.originalFingerprint(id),
        ),
      );
    }
    return result;
  }

  Future<SourceUpdateTarget> prepare(
    int bookId, {
    bool Function()? cancelled,
    void Function(SourceVerificationProgress)? onProgress,
  }) async {
    final target = await store.sourceUpdateTarget(bookId);
    await OriginalIdentity(store, originals).verifyKnown(
      target.fingerprint,
      cancelled: cancelled,
      onProgress: (bytes) => onProgress?.call(
        SourceVerificationProgress(
          bookId,
          false,
          bytes,
          target.fingerprint.fingerprint.bytes,
        ),
      ),
    );
    if (!target.sameIdentity(await store.sourceUpdateTarget(bookId))) {
      throw StateError('原书版本在核验期间发生变化，未准备更新');
    }
    return target;
  }

  Future<BookVersionInfo> publish(
    SourceUpdateTarget target,
    int incomingId, {
    bool Function()? cancelled,
    void Function(SourceVerificationProgress)? onProgress,
  }) async {
    if (cancelled?.call() == true) throw ImportCancelled();
    final incoming = await store.sourceUpdateTarget(incomingId),
        identity = OriginalIdentity(store, originals);
    await identity.verifyKnown(
      incoming.fingerprint,
      cancelled: cancelled,
      onProgress: (bytes) => onProgress?.call(
        SourceVerificationProgress(
          incomingId,
          true,
          bytes,
          incoming.fingerprint.fingerprint.bytes,
        ),
      ),
    );
    await identity.verifyKnown(
      target.fingerprint,
      cancelled: cancelled,
      onProgress: (bytes) => onProgress?.call(
        SourceVerificationProgress(
          target.version.bookId,
          false,
          bytes,
          target.fingerprint.fingerprint.bytes,
        ),
      ),
    );
    final shelf = await ShelfRepository(
      store,
      originals.parent,
    ).byId(target.version.bookId);
    if (shelf == null || shelf.trashed) throw StateError('原书已不存在或进入回收站，未发布更新');
    final cover = ShelfRepository.validCover(shelf.cover) ? shelf.cover : '';
    if (cancelled?.call() == true) throw ImportCancelled();
    return store.publishSourceVersion(
      target,
      incomingId,
      cover: cover,
      cancelled: cancelled,
      expectedIncoming: incoming,
    );
  }
}
