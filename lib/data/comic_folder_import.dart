import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../core/comic_folder_worker.dart';
import '../core/comic_source.dart';
import '../core/ingest_worker.dart' show ImportCancelled;
import '../core/source_fingerprint.dart';
import 'book_import.dart';
import 'original_identity.dart';
import 'reader_store.dart';
import 'source_versions.dart';

typedef PackComicFolder = Future<void> Function(
  String destination,
  void Function(ComicFolderProgress) onProgress,
);

/// The owned archive is adopted directly, so a 2GB folder never needs a second
/// 2GB staging copy. The selected source folder is strictly read-only.
class ComicFolderImportJob {
  ComicFolderImportJob(this.store, this.library);
  final ReaderStore store;
  final Directory library;
  final _worker = ComicFolderWorker();
  bool _cancelled = false, _started = false;
  void Function()? cancelPlatform;
  void cancel() {
    _cancelled = true;
    _worker.cancel();
    cancelPlatform?.call();
  }

  Future<BookImportResult> run(
    String name, {
    String? directory,
    PackComicFolder? pack,
    void Function(ComicFolderProgress)? onProgress,
    bool reuseExisting = true,
    Future<bool?> Function(DuplicateOriginal)? chooseDuplicate,
    Future<SourceImportDecision?> Function(List<SourceVersionCandidate>)?
    chooseSourceVersion,
    Future<void> Function(int)? beforeSourceUpdate,
    void Function(SourceVerificationProgress)? onSourceVerification,
    int? updateBookId,
  }) async {
    if (_started) throw StateError('文件夹任务只能运行一次');
    _started = true;
    File? staged, original;
    var owned = false;
    int? id;
    SourceUpdateTarget? update;
    try {
      if (_cancelled) throw ImportCancelled();
      if (directory == null && pack == null) throw ArgumentError('没有选择文件夹');
      await library.create(recursive: true);
      final suffix = Random.secure().nextInt(0x100000000).toRadixString(16);
      final path = p.join(
        library.path,
        '${DateTime.now().microsecondsSinceEpoch}-$suffix.cbz',
      );
      staged = File('$path.partial');
      original = File(path);
      await staged.create(exclusive: true);
      owned = true;
      if (_cancelled) throw ImportCancelled();
      if (pack != null) {
        await pack(staged.path, onProgress ?? (_) {});
      } else {
        await _worker.run(directory!, staged.path, onProgress: onProgress);
      }
      if (_cancelled) throw ImportCancelled();
      await staged.rename(original.path);
      if (_cancelled) throw ImportCancelled();
      final fingerprint = await fingerprintLocalFile(
        original,
        cancelled: () => _cancelled,
      );
      // Folder names are literal display names, including dots, not file stems.
      final filename = '${p.basename(name)}.cbz';
      var separate = false;
      if (reuseExisting && updateBookId == null) {
        final duplicate = await OriginalIdentity(
          store,
          library,
        ).verifiedDuplicate('comic', fingerprint, cancelled: () => _cancelled);
        if (duplicate != null) {
          final choice = chooseDuplicate == null
              ? (duplicate.trashed ? null : true)
              : await chooseDuplicate(duplicate);
          if (_cancelled) throw ImportCancelled();
          if (choice == null) {
            return BookImportResult(name, BookImportStatus.skipped);
          }
          if (choice) {
            return BookImportResult(
              name,
              BookImportStatus.existing,
              bookId: duplicate.book.id,
            );
          }
          separate = true;
        }
      }
      final versions = SourceVersions(store, library);
      var requested = updateBookId;
      if (requested == null && chooseSourceVersion != null && !separate) {
        final candidates = await versions.candidates(filename, fingerprint);
        if (_cancelled) throw ImportCancelled();
        if (candidates.isNotEmpty) {
          final decision = await chooseSourceVersion(candidates);
          if (_cancelled) throw ImportCancelled();
          if (decision == null) {
            return BookImportResult(name, BookImportStatus.skipped);
          }
          requested = decision.updateBookId;
          if (requested != null &&
              !candidates.any((c) => c.book.id == requested && c.verifiable)) {
            throw StateError('更新目标不是可核验的同名漫画');
          }
        }
      }
      if (requested != null) {
        update = await versions.prepare(
          requested,
          cancelled: () => _cancelled,
          onProgress: onSourceVerification,
        );
        if (update.fingerprint.format != 'comic') {
          throw StateError('图片文件夹只能更新漫画原文');
        }
        if (update.fingerprint.fingerprint == fingerprint) {
          return BookImportResult(
            name,
            BookImportStatus.existing,
            bookId: requested,
          );
        }
        await beforeSourceUpdate?.call(requested);
        if (_cancelled) throw ImportCancelled();
      }
      id = await store.addBook(name, original.path, kind: 'comic');
      await store.saveOriginalFingerprint(id, filename, 'comic', fingerprint);
      if (_cancelled) throw ImportCancelled();
      final pages = await indexComicArchive(original.path);
      if (_cancelled) throw ImportCancelled();
      await store.saveComicIndex(id, pages, path: original.path);
      final published = update == null
          ? null
          : await versions.publish(
              update,
              id,
              cancelled: () => _cancelled,
              onProgress: onSourceVerification,
            );
      return BookImportResult(
        name,
        BookImportStatus.imported,
        bookId: id,
        previousBookId: update?.version.bookId,
        versionRevision: published?.revision,
        notice: published == null
            ? ''
            : '已更新为第 ${published.revision} 版；完整旧漫画与记录已保留，新版从开头开始。',
      );
    } catch (error) {
      final paused = _cancelled || error is ImportCancelled;
      if (id != null) await store.setState(id, paused ? 'cancelled' : 'failed');
      return BookImportResult(
        name,
        paused ? BookImportStatus.paused : BookImportStatus.failed,
        bookId: id,
        error: paused ? '图片文件夹导入已暂停；继续时请重新选择。源文件夹保持不变。' : '$error',
      );
    } finally {
      if (owned) {
        // Only exact, freshly reserved library paths are eligible for cleanup.
        for (final file in [staged, if (id == null) original]) {
          if (file == null) continue;
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {
            await store.customStatement(
              'INSERT OR IGNORE INTO file_cleanup VALUES(?)',
              ['originals/${p.basename(file.path)}'],
            );
          }
        }
      }
    }
  }
}
