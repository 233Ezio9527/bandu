import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:drift/drift.dart' show Variable;

import '../core/ingest_worker.dart';
import '../core/text_encoding.dart';
import '../core/comic_source.dart';
import '../core/source_fingerprint.dart';
import 'reader_store.dart';
import 'original_identity.dart';
import 'source_versions.dart';
import 'import_review.dart';
import 'import_ai_settings.dart';
import 'pdf_import_validation.dart';
import 'chapter_rules.dart';
import '../core/chapter_pattern.dart';
import '../core/text_filter_policy.dart';
import '../ai/repository.dart';
import '../ai/templates.dart';
import '../ai/models.dart';

enum BookImportStatus { imported, existing, skipped, paused, failed }

class SourceImportDecision {
  const SourceImportDecision.separate() : updateBookId = null;
  const SourceImportDecision.update(int bookId) : updateBookId = bookId;
  final int? updateBookId;
}

class BookImportResult {
  const BookImportResult(
    this.name,
    this.status, {
    this.bookId,
    this.error = '',
    this.notice = '',
    this.previousBookId,
    this.versionRevision,
  });
  final String name, error, notice;
  final BookImportStatus status;
  final int? bookId;
  final int? previousBookId, versionRevision;
  bool get updated => previousBookId != null;
}

/// One original file and one bounded producer at a time. No network operations.
class BookImportJob {
  BookImportJob(this.store, this.library, {PdfImportValidator? pdfValidator})
    : _pdfValidator = pdfValidator ?? const PdfImportValidator();
  final ReaderStore store;
  final Directory library;
  final PdfImportValidator _pdfValidator;
  IngestJob? _worker;
  StreamIterator<List<int>>? _input;
  Future<void>? _copyCancellation;
  bool _cancelled = false;
  bool _started = false;
  void cancel() {
    _cancelled = true;
    _worker?.cancel();
    final input = _input;
    if (input != null) {
      _copyCancellation ??= input.cancel().then<void>((_) {});
    }
  }

  Future<SourceFingerprint> _copy(
    Stream<List<int>> source,
    File destination,
  ) async {
    final input = StreamIterator(source);
    _input = input;
    final output = await destination.open(mode: FileMode.write);
    final fingerprint = SourceFingerprintBuilder();
    try {
      while (!_cancelled && await input.moveNext()) {
        if (_cancelled) break;
        await output.writeFrom(input.current);
        fingerprint.add(input.current);
      }
      return fingerprint.finish();
    } finally {
      try {
        await input.cancel();
        await _copyCancellation;
      } finally {
        _input = null;
        await output.close();
      }
    }
  }

  Future<BookImportResult> run(
    String name,
    Stream<List<int>> source, {
    Future<TextEncoding?> Function(File file, String name)? chooseEncoding,
    void Function(ImportProgress)? onProgress,
    Directory? markdownDirectory,
    bool reuseExisting = false,
    Future<bool?> Function(DuplicateOriginal candidate)? chooseDuplicate,
    void Function(OriginalIdentityProgress progress)? onIdentityProgress,
    Future<SourceImportDecision?> Function(List<SourceVersionCandidate>)?
    chooseSourceVersion,
    Future<void> Function(int bookId)? beforeSourceUpdate,
    void Function(SourceVerificationProgress progress)? onSourceVerification,
    int? updateBookId,
    ImportReviewSettings? settings,
    Future<ImportReviewSettings?> Function(
      File file,
      String name,
      ImportReviewSettings defaults,
    )?
    reviewImport,
  }) async {
    if (_started) throw StateError('每个导入任务只能运行一次');
    _started = true;
    int? id;
    File? original;
    var stagedOwned = false;
    var unavailableLegacy = 0;
    var separateCopyChosen = false;
    SourceUpdateTarget? update;
    String getNotice() => unavailableLegacy == 0
        ? ''
        : '有 $unavailableLegacy 本旧书的原文件无法核验，本次仅对已核验文件判重。';
    try {
      final ext = p.extension(name).toLowerCase();
      if (!['.txt', '.md', '.epub', '.pdf', '.zip', '.cbz'].contains(ext)) {
        throw const FormatException('暂不支持此文件类型');
      }
      if (_cancelled) throw ImportCancelled();
      await library.create(recursive: true);
      final suffix = Random.secure().nextInt(0x100000000).toRadixString(16);
      original = File(
        p.join(
          library.path,
          '${DateTime.now().microsecondsSinceEpoch}-$suffix$ext',
        ),
      );
      await original.create(exclusive: true);
      stagedOwned = true;
      final fingerprint = await _copy(source, original);
      if (_cancelled) throw ImportCancelled();
      if (reuseExisting && updateBookId == null) {
        final identity = OriginalIdentity(store, library);
        final format = sourceFormatForName(name)!;
        var duplicate = await identity.verifiedDuplicate(
          format,
          fingerprint,
          cancelled: () => _cancelled,
        );
        if (duplicate == null) {
          // Existing verified copies need no unrelated legacy scan. When an
          // old library needs discovery, only same-format/size/hash candidates
          // undergo canonical-body validation; other originals remain untouched.
          unavailableLegacy = await identity.fillLegacy(
            cancelled: () => _cancelled,
            onProgress: onIdentityProgress,
            matchingFormat: format,
            matchingFingerprint: fingerprint,
          );
          duplicate = await identity.verifiedDuplicate(
            format,
            fingerprint,
            cancelled: () => _cancelled,
          );
        }
        if (duplicate != null) {
          final choice = chooseDuplicate == null
              ? (duplicate.trashed ? null : true)
              : await chooseDuplicate(duplicate);
          if (_cancelled) throw ImportCancelled();
          if (choice == null) {
            return BookImportResult(
              name,
              BookImportStatus.skipped,
              notice: getNotice(),
            );
          }
          if (choice) {
            return BookImportResult(
              name,
              BookImportStatus.existing,
              bookId: duplicate.book.id,
              notice: getNotice(),
            );
          }
          separateCopyChosen = true;
        }
      }
      final versions = SourceVersions(store, library);
      var requestedUpdate = updateBookId;
      if (requestedUpdate == null &&
          chooseSourceVersion != null &&
          !separateCopyChosen) {
        final candidates = await versions.candidates(name, fingerprint);
        if (_cancelled) throw ImportCancelled();
        if (candidates.isNotEmpty) {
          final decision = await chooseSourceVersion(candidates);
          if (_cancelled) throw ImportCancelled();
          if (decision == null) {
            return BookImportResult(
              name,
              BookImportStatus.skipped,
              notice: getNotice(),
            );
          }
          requestedUpdate = decision.updateBookId;
          if (requestedUpdate != null &&
              !candidates.any(
                (c) => c.book.id == requestedUpdate && c.verifiable,
              )) {
            throw StateError('更新目标不是可核验的同名原书');
          }
        }
      }
      if (requestedUpdate != null) {
        update = await versions.prepare(
          requestedUpdate,
          cancelled: () => _cancelled,
          onProgress: onSourceVerification,
        );
        if (update.fingerprint.format == sourceFormatForName(name) &&
            update.fingerprint.fingerprint == fingerprint) {
          return BookImportResult(
            name,
            BookImportStatus.existing,
            bookId: requestedUpdate,
            notice: '所选文件与当前原文完全相同，原有进度和记录已保留。',
          );
        }
      }
      var reviewSettings = settings ?? const ImportReviewSettings();
      final settingsProvided = settings != null || reviewImport != null;
      if (requestedUpdate != null) {
        final old = await store
            .customSelect(
              'SELECT config FROM reading_options WHERE book_id=?',
              variables: [Variable(requestedUpdate)],
            )
            .getSingleOrNull();
        final config = old == null
            ? <String, dynamic>{}
            : jsonDecode(old.read<String>('config')) as Map;
        final metadata = await store
            .customSelect(
              'SELECT content_type FROM book_library WHERE book_id=?',
              variables: [Variable(requestedUpdate)],
            )
            .getSingleOrNull();
        reviewSettings = reviewSettings.copyWith(
          filterRules: reviewSettings.overrideFilters
              ? reviewSettings.filterRules
              : [
                  for (final rule in config['textFilters'] as List? ?? const [])
                    TextFilterRule.fromJson(rule as Map),
                ],
          chapterPreferences: reviewSettings.overrideChapters
              ? reviewSettings.chapterPreferences
              : ChapterRulePreferences.fromJson(
                  config['chapterRules'] as Map? ?? const {},
                ),
          inheritedContentType: metadata?.read<String>('content_type'),
        );
      }
      reviewSettings.validate();
      final templates = CompanionTemplateRepository(AiRepository(store));
      var template = await templates.resolveForImport(
        reviewSettings.templateName,
        updating: requestedUpdate != null,
      );
      var templateFields = reviewSettings.templateFields ?? template?.fields;
      final initialTemplateChoice = reviewSettings.templateName;
      final initialTemplateConfig = template == null
          ? null
          : jsonEncode(template.toJson());
      if (reviewImport != null) {
        final selected = await reviewImport(original, name, reviewSettings);
        if (_cancelled) throw ImportCancelled();
        if (selected == null) {
          return BookImportResult(name, BookImportStatus.skipped);
        }
        reviewSettings = selected;
      }
      template = await templates.resolveForImport(
        reviewSettings.templateName,
        updating: requestedUpdate != null,
      );
      templateFields = reviewSettings.templateFields ?? template?.fields;
      if (reviewSettings.templateStamp != null &&
          (requestedUpdate == null || reviewSettings.templateName != null) &&
          reviewSettings.templateStamp != companionTemplateStamp(template)) {
        throw StateError('模板与已确认的预览不一致，请重新选择并预览；文件尚未导入');
      }
      if (reviewImport != null &&
          reviewSettings.templateName == initialTemplateChoice &&
          (template == null ? null : jsonEncode(template.toJson())) !=
              initialTemplateConfig) {
        throw StateError('默认模板在预览期间发生变化，请重新预览');
      }
      if (template != null) {
        await templates.validateEntry(template);
        template.applyAi(const CompanionSettings(), templateFields!);
      } else if (reviewSettings.templateFields != null &&
          reviewSettings.templateName != '') {
        throw StateError('所选模板已不可用，请重新选择');
      }
      if (!reviewSettings.overrideAi &&
          templateFields?.contains(TemplateField.analysisMode) == true &&
          template != null) {
        reviewSettings = reviewSettings.copyWith(
          analysisMode: template.analysisMode,
        );
      }
      if ((ext == '.txt' || ext == '.md') &&
          chooseEncoding != null &&
          reviewImport == null) {
        // A manual chooser must run before automatic probing can reject a
        // valid BOM-less UTF-16 file. The chosen encoding still goes through
        // bounded preview validation and the full streaming decoder below.
        final selected = await chooseEncoding(original, name);
        if (_cancelled) throw ImportCancelled();
        if (selected == null) {
          return BookImportResult(name, BookImportStatus.skipped);
        }
        reviewSettings = reviewSettings.copyWith(encoding: selected);
      }
      reviewSettings = await resolveImportReviewSettings(
        original,
        name,
        reviewSettings,
      );
      final encoding = reviewSettings.encoding ?? TextEncoding.utf8;
      final contentType = await resolveImportContentType(
        original,
        name,
        reviewSettings,
      );
      if (settingsProvided && contentType != 'comic') {
        await validateImportAiSettings(store, reviewSettings);
      }
      // A confirmed custom rule is validated before pausing old work or
      // publishing any new canonical row, including shared batch settings.
      if (settingsProvided &&
          (reviewSettings.overrideChapters ||
              reviewSettings.chapterPreferences.pattern !=
                  defaultChapterPattern) &&
          ['.txt', '.md'].contains(ext)) {
        final validation = ImportReviewJob();
        try {
          await validation.inspect(
            original,
            name,
            reviewSettings,
            cancelled: () => _cancelled,
          );
        } finally {
          validation.cancel();
        }
      }
      // Skipping the per-file preview never skips PDF structural validation.
      // Do this before pausing an old source or publishing any canonical row.
      if (ext == '.pdf') {
        await _pdfValidator.validate(original, cancelled: () => _cancelled);
      }
      if (reviewImport != null &&
          await fingerprintLocalFile(original, cancelled: () => _cancelled) !=
              fingerprint) {
        throw StateError('原文件在预览期间发生变化，请重新导入');
      }
      if (_cancelled) throw ImportCancelled();
      if (requestedUpdate != null) {
        await beforeSourceUpdate?.call(requestedUpdate);
      }
      if (_cancelled) throw ImportCancelled();
      final kind = ext == '.pdf'
          ? 'pdf'
          : ['.zip', '.cbz'].contains(ext)
          ? 'comic'
          : 'text';
      id = await store.addBook(
        p.basenameWithoutExtension(name),
        original.path,
        kind: kind,
      );
      await store.saveOriginalFingerprint(
        id,
        p.basename(name),
        sourceFormatForName(name)!,
        fingerprint,
      );
      if (_cancelled) throw ImportCancelled();
      if (kind == 'comic') {
        final sourcePath = original.path;
        final pages = await indexComicArchive(sourcePath);
        if (_cancelled) throw ImportCancelled();
        await store.saveComicIndex(id, pages, path: sourcePath);
      }
      if (kind == 'text') {
        final worker = IngestJob();
        _worker = worker;
        final bookId = id;
        if (ext != '.epub') {
          await store.customStatement(
            'INSERT INTO reading_options VALUES(?,?)',
            [
              id,
              jsonEncode({'importEncoding': encoding.name}),
            ],
          );
        }
        await worker.run(
          original.path,
          (blocks) => store.addBlocks(bookId, blocks),
          onProgress ?? (_) {},
          encoding: encoding,
          onChapters: (chapters) => store.addChapters(bookId, chapters),
          onAnchors: ext == '.epub'
              ? (a) => store.addEpubAnchors(bookId, a)
              : null,
          onLinks: ext == '.epub' ? (l) => store.addEpubLinks(bookId, l) : null,
          onNavigation: ext == '.epub'
              ? (e, n) => store.finishEpubNavigation(bookId, e, n)
              : null,
          onPresentation: ext == '.epub'
              ? (runs) => store.addPresentation(bookId, runs)
              : null,
        );
        if (_cancelled) throw ImportCancelled();
        if (ext == '.epub') await store.finishPresentation(id);
        if (ext == '.md') {
          await store.ensureMarkdownPresentation(
            BookEntry(
              id,
              p.basenameWithoutExtension(name),
              original.path,
              0,
              0,
              'importing',
              'text',
            ),
            resourceRoot: markdownDirectory,
            cancelled: () => _cancelled,
          );
        }
        await store.setState(id, 'ready');
      }
      if (settingsProvided) {
        if (['text', 'pdf'].contains(kind) &&
            (update == null || reviewSettings.overrideFilters)) {
          await store.saveTextFilters(id, reviewSettings.filterRules);
        }
        if (kind == 'text' && ext != '.epub') {
          if (update == null || reviewSettings.overrideChapters) {
            final row = await store
                .customSelect(
                  'SELECT config FROM reading_options WHERE book_id=?',
                  variables: [Variable(id)],
                )
                .getSingleOrNull();
            final config = row == null
                ? <String, dynamic>{}
                : jsonDecode(row.read<String>('config')) as Map;
            config['chapterRules'] = reviewSettings.chapterPreferences.toJson();
            await store.customStatement(
              'INSERT OR REPLACE INTO reading_options VALUES(?,?)',
              [id, jsonEncode(config)],
            );
          }
          final record = await store
              .customSelect(
                'SELECT * FROM books WHERE id=?',
                variables: [Variable(id)],
              )
              .getSingle();
          final book = BookEntry(
            id,
            record.read<String>('title'),
            record.read<String>('path'),
            record.read<int>('units'),
            record.read<int>('blocks'),
            'ready',
            'text',
          );
          if (book.units > 0) {
            final job = ChapterRuleJob();
            final preferences = reviewSettings.chapterPreferences;
            final preview = await job.preview(
              store,
              book,
              preferences.pattern,
              caseSensitive: preferences.caseSensitive,
              segmentUnits: preferences.segmentUnits,
              isCancelled: () => _cancelled,
            );
            await store.applyChapterPreview(preview);
          }
        }
      }
      BookVersionInfo? published;
      await store.transaction(() async {
        if (_cancelled) throw ImportCancelled();
        if (update != null) {
          published = await versions.publish(
            update,
            id!,
            cancelled: () => _cancelled,
            onProgress: onSourceVerification,
          );
        }
        // Publication first inherits the old logical metadata and settings.
        // Explicit import overrides and the family head commit atomically.
        if (update == null || reviewSettings.contentType != null) {
          await store.setShelfMetadata(id!, contentType: contentType);
        }
        if (template != null) {
          await templates.assertCurrent(template);
          await templates.applyTo(
            [id!],
            template!,
            fields: templateFields,
            canCommit: () => !_cancelled,
          );
        }
        if (settingsProvided) {
          await applyImportAiSettings(
            store,
            id!,
            reviewSettings,
            updating: update != null,
            contentType: contentType,
          );
        }
        if (_cancelled) throw ImportCancelled();
      });
      return BookImportResult(
        name,
        BookImportStatus.imported,
        bookId: id,
        notice: [
          getNotice(),
          if (published != null)
            '已更新为第 ${published!.revision} 版；完整旧原文与引用已保留。新版从开头开始，未继承旧版已读范围。',
        ].where((s) => s.isNotEmpty).join('\n'),
        previousBookId: update?.version.bookId,
        versionRevision: published?.revision,
      );
    } catch (error) {
      final paused = error is ImportCancelled;
      if (id != null) await store.setState(id, paused ? 'cancelled' : 'failed');
      return BookImportResult(
        name,
        paused ? BookImportStatus.paused : BookImportStatus.failed,
        bookId: id,
        error: paused
            ? (id == null
                  ? '导入已暂停；本文件尚未创建书籍，临时副本已清理。继续时请重新选择文件。'
                  : '导入已暂停；原始文件和已写入部分保留。当前尚不支持断点续传，请重新选择文件重新导入。')
            : '$error',
      );
    } finally {
      _worker = null;
      if (id == null &&
          stagedOwned &&
          original != null &&
          await original.exists()) {
        await original.delete();
      }
    }
  }
}
