import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:isolate';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';

import 'schema_version.dart';
import 'content_removal_schema.dart';
import 'restore_usage.dart';

import 'package:crypto/crypto.dart';

import '../core/text_blocks.dart';
import '../core/draft_write_queue.dart';
import '../core/epub_source.dart';
import '../core/epub_presentation.dart';
import '../core/epub_navigation.dart';
import '../core/ingest_worker.dart';
import '../core/read_scope.dart';
import '../core/recall.dart';
import '../core/material_evidence.dart';
import '../core/text_filter_policy.dart';
import '../core/chapter_pattern.dart';
import '../core/comic_source.dart';
import '../core/markdown_presentation.dart';
import '../core/markdown_resources.dart';
import '../core/markdown_index_codec.dart';
import '../core/local_font.dart';
import '../core/source_fingerprint.dart';
import '../core/pdf_text.dart';
import 'chapter_rules.dart';
import '../ai/pricing.dart';

part 'recall_index.dart';
part 'text_filters.dart';
part 'reading_marks.dart';
part 'reading_tools.dart';
part 'comic_data.dart';
part 'pdf_data.dart';
part 'ai_usage.dart';
part 'analysis_data.dart';
part 'analysis_index.dart';
part 'report_data.dart';
part 'epub_navigation_data.dart';
part 'markdown_data.dart';
part 'local_fonts.dart';
part 'original_fingerprints.dart';
part 'summary_edits.dart';
part 'epub_chapter_documents.dart';
part 'book_versions.dart';
part 'shelf_metadata.dart';
part 'content_removals.dart';
part 'source_cleanup_store.dart';

class ReadingState {
  const ReadingState({
    this.offset = 0,
    this.fontSize = 20,
    this.chapterOrdinal,
  });
  final int offset;
  final double fontSize;
  final int? chapterOrdinal;
}

class BookEntry {
  const BookEntry(
    this.id,
    this.title,
    this.path,
    this.units,
    this.blocks,
    this.state,
    this.kind,
  );
  final int id;
  final String title;
  final String path;
  final int units;
  final int blocks;
  final String state;
  final String kind;
}

class ReaderStore extends GeneratedDatabase {
  ReaderStore(File file) : super(NativeDatabase.createInBackground(file));
  ReaderStore.forTest(super.executor);
  final _recallJobs = <int, Future<void>>{};
  final _markdownJobs = <int, Future<void>>{};
  final _pdfJobs = <int, Future<void>>{};
  final _pdfCancels = <int, void Function()>{};
  final _filterCache = <String, TextFilterPolicy>{};
  final _activeTransactions = <Future<void>>{};
  final _generatedRemovals = StreamController<Set<(String, int)>>.broadcast(
    sync: true,
  );
  Stream<Set<(String, int)>> get generatedRemovals => _generatedRemovals.stream;
  final _sourceRemovals = StreamController<Set<int>>.broadcast(sync: true);
  Stream<Set<int>> get sourceRemovals => _sourceRemovals.stream;
  void notifySourceRemovals(Set<int> removed) {
    if (!_sourceRemovals.isClosed && removed.isNotEmpty) {
      _sourceRemovals.add(Set.unmodifiable(removed));
    }
  }

  /// Publish only after the cleanup transaction has committed successfully.
  void notifyGeneratedRemovals(Set<(String, int)> removed) {
    if (!_generatedRemovals.isClosed && removed.isNotEmpty) {
      _generatedRemovals.add(Set.unmodifiable(removed));
    }
  }

  Future<void>? _closing;
  bool _transactionsClosed = false;

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) {
    if (_transactionsClosed) return Future<T>.error(StateError('书库正在关闭'));
    final finished = Completer<void>();
    _activeTransactions.add(finished.future);
    return super.transaction(action, requireNew: requireNew).whenComplete(() {
      _activeTransactions.remove(finished.future);
      finished.complete();
    });
  }

  @override
  Future<void> close() => _closing ??= _finishAndClose();
  Future<void> _finishAndClose() async {
    for (final cancel in _pdfCancels.values.toList()) {
      cancel();
    }
    // Timer-driven position/read writes can still be committing when their
    // widget is disposed. Let them (including nested transactions) finish.
    while (_activeTransactions.isNotEmpty ||
        DraftIoQueue.hasPending(this) ||
        _markdownJobs.isNotEmpty ||
        _recallJobs.isNotEmpty ||
        _pdfJobs.isNotEmpty) {
      final tasks = <Future<void>>[
        ..._activeTransactions,
        DraftIoQueue.drain(this),
        for (final job in _markdownJobs.values) _settleForClose(job),
        for (final job in _recallJobs.values) _settleForClose(job),
        for (final job in _pdfJobs.values) _settleForClose(job),
      ];
      await Future.wait(tasks);
    }
    _transactionsClosed = true;
    await super.close();
    unawaited(_generatedRemovals.close());
    unawaited(_sourceRemovals.close());
  }

  Future<void> _settleForClose(Future<void> task) async {
    try {
      await task;
    } catch (_) {
      /* The task owner handles its original error. */
    }
  }

  Future<void> waitForRecall(int bookId) async {
    await _recallJobs[bookId];
  }

  @override
  int get schemaVersion => readerSchemaVersion;
  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];
  @override
  List<DatabaseSchemaEntity> get allSchemaEntities => const [];
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await customStatement('''CREATE TABLE books (
          id INTEGER PRIMARY KEY, title TEXT NOT NULL, path TEXT NOT NULL,
          units INTEGER NOT NULL DEFAULT 0, blocks INTEGER NOT NULL DEFAULT 0,
          state TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text')''');
      await customStatement('''CREATE TABLE blocks (
          book_id INTEGER NOT NULL REFERENCES books(id), ordinal INTEGER NOT NULL,
          start INTEGER NOT NULL, body TEXT NOT NULL,
          PRIMARY KEY(book_id, ordinal)) WITHOUT ROWID''');
      await customStatement(
        'CREATE INDEX block_source_offset ON blocks(book_id,start)',
      );
      await customStatement('''CREATE TABLE quotes (
          id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
          start INTEGER NOT NULL, end INTEGER NOT NULL, body TEXT NOT NULL)''');
      await _createReadingTables();
      await _createPresentationTables();
      await _createEpubNavigationTables();
      await _createMarkdownTables();
      await _createLocalFonts();
      await _createOriginalFingerprints();
      await _createAiTables();
      await _createReadRanges();
      await _createRecallTables();
      await _createIdeaTables();
      await _createLibraryTables();
      await _createShelfMetadata();
      await _createReadingMarks();
      await _createReadingTools();
      await _createComicTables();
      await _createPdfTables();
      await _createPageBookmarks();
      await _createAnalysisTables();
      await _createAiUsage();
      await _createAnalysisIndex();
      await _createReportTables();
      await _createIdeaRevisions();
      await _createSummaryEdits();
      await _createEpubChapterDocuments();
      await _createBookVersions();
      await _createIdeaAttachmentFields();
      await _createContentRemovalTables();
      for (final sql in restoreUsageSchema) {
        await customStatement(sql);
      }
    },
    onUpgrade: (m, from, to) async {
      if (from > to) throw StateError('此书库由更新版本创建，请使用新版，或手动恢复升级前的数据库快照');
      if (from < 24) await _createLocalFonts();
      if (from < 25) await _createOriginalFingerprints();
      if (from < 26) await _createSummaryEdits();
      if (from < 22) await _createMarkdownTables();
      if (from < 21) await _createEpubNavigationTables();
      if (from < 17) {
        await _createAnalysisTables();
        if (from >= 16) {
          await customStatement(
            'ALTER TABLE ai_usage_attempts ADD COLUMN analysis_job_id INTEGER REFERENCES analysis_jobs(id)',
          );
          await customStatement(
            'CREATE INDEX ai_usage_job_order ON ai_usage_attempts(analysis_job_id,id)',
          );
        }
      }
      if (from < 13) await _createComicTables();
      if (from < 18) {
        await _createAnalysisIndex();
        await _createReportTables();
        if (from >= 16) {
          await customStatement(
            'ALTER TABLE ai_usage_attempts ADD COLUMN report_id INTEGER REFERENCES reports(id)',
          );
          await customStatement(
            'CREATE INDEX ai_usage_report_order ON ai_usage_attempts(report_id,id)',
          );
        }
      }
      if (from < 14) await _createPdfTables();
      if (from < 15) await _createPageBookmarks();
      if (from < 16) await _createAiUsage();
      if (from < 7) await _createReadRanges();
      if (from < 5) await _createAiTables();
      if (from == 5) await _upgradeConversations();
      if (from < 2) await _createReadingTables();
      if (from < 3) await _createPresentationTables();
      if (from >= 3 && from < 4) {
        await customStatement('ALTER TABLE epub_runs ADD COLUMN document TEXT');
      }
      if (from >= 2 && from < 4) {
        await customStatement(
          'ALTER TABLE reading_state ADD COLUMN chapter_ordinal INTEGER',
        );
      }
      if (from < 8) await _createRecallTables();
      if (from < 9) await _createIdeaTables();
      if (from < 10) await _createLibraryTables();
      if (from < 11) await _createReadingMarks();
      if (from < 12) await _createReadingTools();
      if (from < 20) {
        final columns = (await customSelect(
          'PRAGMA table_info(ai_usage_attempts)',
        ).get()).map((row) => row.read<String>('name')).toSet();
        for (final column in const {
          'reported_input': 'INTEGER',
          'reported_output': 'INTEGER',
          'reported_cached_input': 'INTEGER',
          'pricing_json': 'TEXT',
        }.entries) {
          if (!columns.contains(column.key)) {
            await customStatement(
              'ALTER TABLE ai_usage_attempts ADD COLUMN ${column.key} ${column.value}',
            );
          }
        }
      }
      if (from < 19) {
        final columns = (await customSelect(
          'PRAGMA table_info(ideas)',
        ).get()).map((row) => row.read<String>('name')).toSet();
        for (final field in const {
          'title': "TEXT NOT NULL DEFAULT ''",
          'favorite': 'INTEGER NOT NULL DEFAULT 0',
          'deleted': 'INTEGER NOT NULL DEFAULT 0',
          'updated': "TEXT NOT NULL DEFAULT ''",
        }.entries) {
          if (!columns.contains(field.key)) {
            await customStatement(
              'ALTER TABLE ideas ADD COLUMN ${field.key} ${field.value}',
            );
          }
        }
        await _createIdeaRevisions();
      }
      if (from < 27) {
        await _createEpubChapterDocuments();
        await _backfillEpubChapterDocuments();
      }
      if (from < 28) {
        await _createBookVersions();
        await _backfillBookVersions();
      }
      if (from < 29) await _createIdeaAttachmentFields();
      if (from < 30) await _createContentRemovalTables();
      if (from < 31) {
        for (final sql in restoreUsageSchema) {
          await customStatement(sql);
        }
      }
      if (from < 32) await _createShelfMetadata();
    },
    beforeOpen: (details) async {
      await _installContentRemovalTriggers();
      await customStatement('PRAGMA foreign_keys=ON');
      await customStatement('PRAGMA journal_mode=WAL');
      await customStatement('PRAGMA cache_size=-8192');
      await customStatement('PRAGMA temp_store=FILE');
      await customStatement(
        'CREATE INDEX IF NOT EXISTS quotes_source_window ON quotes(book_id,start,id,end)',
      );
    },
  );

  Future<void> _createLibraryTables() async {
    await customStatement('''CREATE TABLE IF NOT EXISTS book_library (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), group_name TEXT NOT NULL DEFAULT '',
      tags TEXT NOT NULL DEFAULT '[]', cover TEXT NOT NULL DEFAULT '',
      sort_key REAL NOT NULL, trashed INTEGER NOT NULL DEFAULT 0)''');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS library_order ON book_library(trashed,sort_key,book_id)',
    );
    await customStatement(
      'CREATE TABLE IF NOT EXISTS shelf_groups(name TEXT PRIMARY KEY)',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS shelf_tags (
      book_id INTEGER NOT NULL REFERENCES books(id), tag TEXT NOT NULL,
      PRIMARY KEY(tag,book_id)) WITHOUT ROWID''');
    await customStatement(
      'CREATE TABLE IF NOT EXISTS reading_options(book_id INTEGER PRIMARY KEY REFERENCES books(id),config TEXT NOT NULL)',
    );
    await customStatement(
      'CREATE TABLE IF NOT EXISTS companion_templates(name TEXT PRIMARY KEY,config TEXT NOT NULL)',
    );
    await customStatement(
      'CREATE TABLE IF NOT EXISTS file_cleanup(name TEXT PRIMARY KEY)',
    );
  }

  Future<void> _createPageBookmarks() async {
    await customStatement('''CREATE TABLE IF NOT EXISTS page_bookmarks (
      id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL REFERENCES books(id),
      kind TEXT NOT NULL CHECK(kind IN ('pdf','comic')),page INTEGER NOT NULL CHECK(page>=0),
      anchor TEXT NOT NULL,label TEXT NOT NULL DEFAULT '',note TEXT NOT NULL DEFAULT '',
      UNIQUE(book_id,page))''');
  }

  Future<void> _createIdeaTables() async {
    await customStatement('''CREATE TABLE IF NOT EXISTS ideas (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
      body TEXT NOT NULL, tags TEXT NOT NULL, created TEXT NOT NULL,
      explanation_id INTEGER REFERENCES ai_explanations(id), excerpt TEXT NOT NULL,
      title TEXT NOT NULL DEFAULT '', favorite INTEGER NOT NULL DEFAULT 0,
      deleted INTEGER NOT NULL DEFAULT 0, updated TEXT NOT NULL DEFAULT '')''');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idea_book ON ideas(book_id,id)',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS idea_tags (
      idea_id INTEGER NOT NULL REFERENCES ideas(id), tag TEXT NOT NULL,
      PRIMARY KEY(tag,idea_id)) WITHOUT ROWID''');
    await customStatement('''CREATE TABLE IF NOT EXISTS idea_runs (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
      idea_id INTEGER REFERENCES ideas(id), parent_id INTEGER REFERENCES idea_runs(id),
      kind TEXT NOT NULL, question TEXT NOT NULL, snapshot TEXT NOT NULL,
      settings TEXT NOT NULL, model TEXT NOT NULL, created TEXT NOT NULL,
      content TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'running',
      error TEXT NOT NULL DEFAULT '', usage INTEGER)''');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idea_run_book ON idea_runs(book_id,id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idea_run_thread ON idea_runs(idea_id,id)',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS idea_drafts (
      name TEXT PRIMARY KEY, body TEXT NOT NULL)''');
  }

  Future<void> _createIdeaRevisions() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idea_active_order ON ideas(deleted,favorite,id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idea_book_active_order ON ideas(book_id,deleted,id)',
    );
    await customStatement(
      '''CREATE TABLE IF NOT EXISTS idea_revisions (
      id INTEGER PRIMARY KEY, idea_id INTEGER NOT NULL REFERENCES ideas(id),
      title TEXT NOT NULL, body TEXT NOT NULL, tags TEXT NOT NULL, created TEXT NOT NULL)''',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idea_revision_order ON idea_revisions(idea_id,id)',
    );
  }

  Future<void> _createIdeaAttachmentFields() async {
    for (final entry in const {
      'ideas': ('attachments', '[]'),
      'idea_revisions': ('context', '{}'),
    }.entries) {
      final columns = (await customSelect(
        'PRAGMA table_info(${entry.key})',
      ).get()).map((row) => row.read<String>('name')).toSet();
      if (!columns.contains(entry.value.$1)) {
        await customStatement(
          "ALTER TABLE ${entry.key} ADD COLUMN ${entry.value.$1} TEXT NOT NULL DEFAULT '${entry.value.$2}'",
        );
      }
    }
  }

  Future<void> _createReadRanges() async {
    await customStatement(
      '''CREATE TABLE read_ranges (
      book_id INTEGER NOT NULL REFERENCES books(id), start INTEGER NOT NULL, end INTEGER NOT NULL,
      PRIMARY KEY(book_id,start), CHECK(start>=0 AND end>start)) WITHOUT ROWID''',
    );
    await customStatement(
      '''CREATE TABLE reading_extent (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), farthest INTEGER NOT NULL)''',
    );
  }

  Future<void> recordReached(int bookId, int end) => customStatement(
    '''INSERT INTO reading_extent VALUES(?,?) ON CONFLICT(book_id)
    DO UPDATE SET farthest=MAX(farthest,excluded.farthest)''',
    [bookId, end],
  );

  Future<int> farthestReached(int bookId) async =>
      (await customSelect(
        'SELECT farthest FROM reading_extent WHERE book_id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull())?.read<int>('farthest') ??
      0;

  /// Seek the predecessor, then scan only starts inside this bounded request.
  Future<List<SourceRange>> readRanges(int bookId, int start, int end) async {
    if (end <= start) return [];
    final rows = await customSelect(
      '''SELECT start,end FROM read_ranges WHERE book_id=? AND start=(
      SELECT MAX(start) FROM read_ranges WHERE book_id=? AND start<=?)
      UNION ALL SELECT start,end FROM read_ranges WHERE book_id=? AND start>? AND start<?''',
      variables: [
        Variable(bookId),
        Variable(bookId),
        Variable(start),
        Variable(bookId),
        Variable(start),
        Variable(end),
      ],
    ).get();
    return rows
        .map((r) => SourceRange(r.read<int>('start'), r.read<int>('end')))
        .where((r) => r.end >= start)
        .toList();
  }

  Future<void> markRead(int bookId, List<SourceRange> ranges) =>
      transaction(() async {
        final book = await customSelect(
          'SELECT units FROM books WHERE id=?',
          variables: [Variable(bookId)],
        ).getSingle();
        for (final value in mergeRanges(ranges)) {
          if (value.end > book.read<int>('units')) {
            throw ArgumentError('已读区间超出原文');
          }
          final old = await readRanges(bookId, value.start, value.end + 1);
          final merged = mergeRanges([
            value,
            ...old.where((r) => r.end >= value.start),
          ]);
          final replacement = merged.singleWhere(
            (r) => r.start <= value.start && r.end >= value.end,
          );
          await customStatement(
            'DELETE FROM read_ranges WHERE book_id=? AND start>=? AND start<=?',
            [bookId, replacement.start, replacement.end],
          );
          await customStatement('INSERT INTO read_ranges VALUES(?,?,?)', [
            bookId,
            replacement.start,
            replacement.end,
          ]);
        }
        final units = ranges.fold<int>(0, (sum, r) => sum + r.end - r.start);
        if (units <= 32768) {
          await refreshRecallBlocks(bookId, ranges);
        } else {
          await customStatement(
            'INSERT OR REPLACE INTO recall_state VALUES(?,0,0)',
            [bookId],
          );
        }
      });

  Future<bool> permitsSource(
    int bookId,
    SourceRange source, {
    required List<SourceRange> visible,
    required int position,
    bool historical = false,
  }) async {
    if ((await imageRanges(bookId, source.start, source.end)).isNotEmpty) {
      return false;
    }
    final read = await readRanges(bookId, source.start, source.end);
    final hidden = await filterRanges(bookId, source.start, source.end);
    if (coversRange(hidden, source)) return false;
    // Paragraph separators have no glyph to mark as stably visible. Whitespace
    // carries no story evidence; unread non-whitespace must still be covered.
    final whitespace = <SourceRange>[];
    if (source.end - source.start <= 32768) {
      final canonical = await selection(bookId, source.start, source.end);
      for (final match in RegExp(r'\s+').allMatches(canonical.text)) {
        whitespace.add(
          SourceRange(source.start + match.start, source.start + match.end),
        );
      }
    }
    return coversRange([
      ...hidden,
      ...whitespace,
      ...visible,
      for (final r in read)
        if (historical || r.start < position)
          SourceRange(
            r.start,
            historical || r.end <= position ? r.end : position,
          ),
    ], source);
  }

  Future<void> _createAiTables() async {
    await customStatement(
      'CREATE TABLE api_profiles (id TEXT PRIMARY KEY, config TEXT NOT NULL)',
    );
    await customStatement(
      'CREATE TABLE companion_settings (book_id INTEGER PRIMARY KEY REFERENCES books(id), config TEXT NOT NULL)',
    );
    await customStatement(
      '''CREATE TABLE ai_explanations (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
      start INTEGER NOT NULL, end INTEGER NOT NULL, source TEXT NOT NULL,
      profile TEXT NOT NULL, settings TEXT NOT NULL, created TEXT NOT NULL,
      parent_id INTEGER REFERENCES ai_explanations(id), content TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'running', error TEXT NOT NULL DEFAULT '',
      usage INTEGER, attempts INTEGER NOT NULL DEFAULT 1,
      topic_id INTEGER, reply_to INTEGER REFERENCES ai_explanations(id),
      question TEXT NOT NULL DEFAULT '', context TEXT NOT NULL DEFAULT '{}')''',
    );
    await customStatement(
      'CREATE INDEX ai_book_history ON ai_explanations(book_id,id)',
    );
    await _conversationIndex();
  }

  Future<void> _conversationIndex() async {
    await customStatement(
      'CREATE INDEX ai_topic_history ON ai_explanations(book_id,topic_id,id)',
    );
    await customStatement(
      'CREATE TABLE ai_drafts (topic_id INTEGER PRIMARY KEY REFERENCES ai_explanations(id),body TEXT NOT NULL)',
    );
  }

  Future<void> _upgradeConversations() async {
    await customStatement(
      'ALTER TABLE ai_explanations ADD COLUMN topic_id INTEGER',
    );
    await customStatement(
      'ALTER TABLE ai_explanations ADD COLUMN reply_to INTEGER REFERENCES ai_explanations(id)',
    );
    await customStatement(
      "ALTER TABLE ai_explanations ADD COLUMN question TEXT NOT NULL DEFAULT ''",
    );
    await customStatement(
      "ALTER TABLE ai_explanations ADD COLUMN context TEXT NOT NULL DEFAULT '{}'",
    );
    await customStatement('UPDATE ai_explanations SET topic_id=id');
    await customStatement(
      '''WITH RECURSIVE roots(id,book_id,root) AS (
      SELECT id,book_id,id FROM ai_explanations WHERE parent_id IS NULL
      UNION ALL SELECT c.id,c.book_id,r.root FROM ai_explanations c JOIN roots r
      ON c.parent_id=r.id AND c.book_id=r.book_id AND c.id>r.id)
      UPDATE ai_explanations SET topic_id=COALESCE((SELECT root FROM roots WHERE roots.id=ai_explanations.id),id)''',
    );
    await _conversationIndex();
  }

  Future<void> _createPresentationTables() async {
    await customStatement(
      '''CREATE TABLE epub_runs (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
      start INTEGER NOT NULL, end INTEGER NOT NULL, style TEXT NOT NULL, image TEXT, document TEXT)''',
    );
    await customStatement(
      'CREATE INDEX epub_run_offset ON epub_runs(book_id,start)',
    );
    await customStatement(
      '''CREATE TABLE epub_format (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), version INTEGER NOT NULL)''',
    );
  }

  Future<void> addPresentation(int bookId, List<EpubRun> runs) => batch((b) {
    for (final r in runs) {
      b.customStatement(
        'INSERT INTO epub_runs(book_id,start,end,style,image,document) VALUES(?,?,?,?,?,?)',
        [bookId, r.start, r.end, r.style.encode(), r.image, r.document],
      );
    }
  });

  Future<void> finishPresentation(int bookId) => customStatement(
    'INSERT OR REPLACE INTO epub_format VALUES(?,2)',
    [bookId],
  );

  /// Upgrade an old EPUB's presentation only after comparing every canonical
  /// block. A failed or cancelled index rolls back; quotes and source stay intact.
  Future<void> ensureEpubPresentation(BookEntry book, IngestJob job) async {
    await requireSourceAvailable(book.id);
    if (!book.path.toLowerCase().endsWith('.epub')) return;
    final ready = await customSelect(
      'SELECT version FROM epub_format WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingleOrNull();
    if (ready != null &&
        ready.read<int>('version') >= 2 &&
        await hasEpubNavigation(book.id)) {
      return;
    }
    await transaction(() async {
      await clearEpubNavigation(book.id);
      await customStatement('DELETE FROM epub_runs WHERE book_id=?', [book.id]);
      final result = await job.run(
        book.path,
        (blocks) async {
          if (blocks.isEmpty) return;
          final rows = await customSelect(
            '''SELECT ordinal,start,body FROM blocks
          WHERE book_id=? AND ordinal>=? AND ordinal<=? ORDER BY ordinal''',
            variables: [
              Variable(book.id),
              Variable(blocks.first.ordinal),
              Variable(blocks.last.ordinal),
            ],
          ).get();
          if (rows.length != blocks.length) {
            throw StateError('原文与 EPUB 不一致，保留原有版本');
          }
          for (var i = 0; i < rows.length; i++) {
            if (rows[i].read<int>('start') != blocks[i].start ||
                rows[i].read<String>('body') != blocks[i].text) {
              throw StateError('原文与 EPUB 不一致，保留原有版本');
            }
          }
        },
        (_) {},
        onPresentation: (runs) => addPresentation(book.id, runs),
        onAnchors: (anchors) => addEpubAnchors(book.id, anchors),
        onLinks: (links) => addEpubLinks(book.id, links),
        onNavigation: (entries, notice) =>
            finishEpubNavigation(book.id, entries, notice),
        onChapters: ready != null && ready.read<int>('version') >= 2
            ? null
            : (entries) async {
                await customStatement(
                  'DELETE FROM epub_chapter_documents WHERE book_id=?',
                  [book.id],
                );
                await customStatement('DELETE FROM chapters WHERE book_id=?', [
                  book.id,
                ]);
                await addChapters(book.id, entries);
              },
      );
      if (result.units != book.units || result.blocks != book.blocks) {
        throw StateError('EPUB 原文长度发生变化，保留原有版本');
      }
      await finishPresentation(book.id);
      await _backfillEpubChapterDocuments(bookId: book.id);
    });
  }

  Future<void> _createReadingTables() async {
    await customStatement(
      '''CREATE TABLE reading_state (
      book_id INTEGER PRIMARY KEY REFERENCES books(id),
      source_offset INTEGER NOT NULL, font_size REAL NOT NULL, chapter_ordinal INTEGER)''',
    );
    await customStatement('''CREATE TABLE chapters (
      book_id INTEGER NOT NULL REFERENCES books(id), ordinal INTEGER NOT NULL,
      title TEXT NOT NULL, path TEXT NOT NULL, start INTEGER NOT NULL,
      end INTEGER NOT NULL, PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID''');
  }

  Future<ReadingState> readingState(int bookId) async {
    final row = await customSelect(
      'SELECT * FROM reading_state WHERE book_id=?',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    return row == null
        ? const ReadingState()
        : ReadingState(
            offset: row.read<int>('source_offset'),
            fontSize: row.read<double>('font_size'),
            chapterOrdinal: row.readNullable<int>('chapter_ordinal'),
          );
  }

  Future<ChapterEntry?> chapterByOrdinal(int bookId, int ordinal) async {
    final row = await customSelect(
      'SELECT * FROM chapters WHERE book_id=? AND ordinal=?',
      variables: [Variable(bookId), Variable(ordinal)],
    ).getSingleOrNull();
    return row == null
        ? null
        : _chapter(row, policy: await filterPolicy(bookId));
  }

  Future<int> ordinalAt(int bookId, int offset) async => (await customSelect(
    'SELECT ordinal FROM blocks WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1',
    variables: [Variable(bookId), Variable(offset)],
  ).getSingle()).read<int>('ordinal');

  Future<ChapterEntry?> chapterAt(int bookId, int offset) async {
    final rows = await customSelect(
      '''SELECT * FROM chapters WHERE book_id=?
      AND start<=? AND (end>? OR (start=? AND end=?)) ORDER BY ordinal LIMIT 1''',
      variables: [
        Variable(bookId),
        Variable(offset),
        Variable(offset),
        Variable(offset),
        Variable(offset),
      ],
    ).get();
    return rows.isEmpty
        ? null
        : _chapter(rows.first, policy: await filterPolicy(bookId));
  }

  Future<ChapterEntry?> adjacentChapter(
    int bookId,
    int ordinal,
    int direction,
  ) async {
    if (direction != -1 && direction != 1) throw ArgumentError('章节方向不合法');
    final rows = await customSelect(
      '''SELECT * FROM chapters WHERE book_id=?
      AND ordinal ${direction > 0 ? '>' : '<'} ? ORDER BY ordinal ${direction > 0 ? 'ASC' : 'DESC'} LIMIT 1''',
      variables: [Variable(bookId), Variable(ordinal)],
    ).get();
    return rows.isEmpty
        ? null
        : _chapter(rows.first, policy: await filterPolicy(bookId));
  }

  ChapterEntry _chapter(QueryRow r, {TextFilterPolicy? policy}) => ChapterEntry(
    policy == null
        ? r.read<String>('title')
        : _chapterTitle(r.read<String>('title'), policy),
    r.read<String>('path'),
    r.read<int>('start'),
    r.read<int>('end'),
    ordinal: r.read<int>('ordinal'),
  );

  String _chapterTitle(String title, TextFilterPolicy policy) {
    final value = policy.redact(title).trim();
    return value.isEmpty ? '已过滤的章节标题' : value;
  }

  /// Local-only indexing. Never load the complete TXT/Markdown into a string.
  Future<void> ensureTextChapters(
    BookEntry book, {
    bool Function()? isCancelled,
  }) async {
    if (book.path.toLowerCase().endsWith('.epub') || book.units == 0) return;
    if ((await chapters(book.id, limit: 1)).isNotEmpty) return;
    final row = await customSelect(
      'SELECT config FROM reading_options WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingleOrNull();
    final config = row == null
        ? const <String, Object?>{}
        : jsonDecode(row.read<String>('config')) as Map;
    final preferences = ChapterRulePreferences.fromJson(
      config['chapterRules'] as Map? ?? {},
    );
    final preview = await ChapterRuleJob().preview(
      this,
      book,
      preferences.pattern,
      caseSensitive: preferences.caseSensitive,
      segmentUnits: preferences.segmentUnits,
      isCancelled: isCancelled,
    );
    if (isCancelled?.call() == true) throw ImportCancelled();
    await transaction(() async {
      if ((await chapters(book.id, limit: 1)).isEmpty) {
        if (isCancelled?.call() == true) throw ImportCancelled();
        await applyChapterPreview(preview);
      }
    });
  }

  Future<ReadingWindow> chapterWindow(
    int bookId,
    int ordinal,
    ChapterEntry chapter,
  ) async {
    final w = await window(bookId, ordinal, count: 2, epubChapter: chapter);
    final blocks = <TextBlock>[];
    for (final b in w.blocks) {
      final a = b.start < chapter.start ? chapter.start : b.start;
      final z = b.end > chapter.end ? chapter.end : b.end;
      if (z > a) {
        blocks.add(
          TextBlock(b.ordinal, a, b.text.substring(a - b.start, z - b.start)),
        );
      }
    }
    if (blocks.isEmpty) blocks.add(TextBlock(ordinal, chapter.start, ''));
    final from = blocks.first.start;
    final to = blocks.last.end;
    final startsParagraph =
        from == chapter.start ||
        from == 0 ||
        (await selection(
          bookId,
          (from - 2).clamp(0, from),
          from,
        )).text.endsWith('\n');
    final endsParagraph =
        to == chapter.end || (blocks.last.text.endsWith('\n'));
    return ReadingWindow(
      bookId,
      blocks,
      startsParagraph: startsParagraph,
      endsParagraph: endsParagraph,
      hidden: w.hidden,
      markupHidden: w.markupHidden,
      markdownResources: w.markdownResources,
      markdownBlocks: w.markdownBlocks
          .where((b) => b.end > from && b.start < to)
          .toList(),
      epubPath: w.epubPath,
      links: w.links.where((l) => l.start <= to && l.end >= from).toList(),
      presentation: w.presentation
          .where(
            (r) => r.start == r.end && r.image != null
                ? r.start >= from &&
                      (r.start < to || (to == chapter.end && r.start == to))
                : r.end > from && r.start < to,
          )
          .toList(),
    );
  }

  Future<void> saveReadingState(
    int bookId,
    ReadingState state, {
    bool recordRead = true,
  }) async {
    if (state.offset < 0 || state.fontSize < 14 || state.fontSize > 32) {
      throw ArgumentError('阅读位置或字号不合法');
    }
    await transaction(() async {
      await customStatement(
        '''INSERT INTO reading_state VALUES(?,?,?,?)
      ON CONFLICT(book_id) DO UPDATE SET source_offset=excluded.source_offset,
      font_size=excluded.font_size, chapter_ordinal=excluded.chapter_ordinal''',
        [bookId, state.offset, state.fontSize, state.chapterOrdinal],
      );
      if (recordRead) await touchBookRead(bookId);
    });
  }

  Future<void> addChapters(int bookId, List<ChapterEntry> chapters) async {
    await transaction(() async {
      for (var i = 0; i < chapters.length; i += 500) {
        await batch((batch) {
          for (var j = i; j < (i + 500).clamp(0, chapters.length); j++) {
            final c = chapters[j];
            batch.customStatement('INSERT INTO chapters VALUES(?,?,?,?,?,?)', [
              bookId,
              j,
              c.title,
              c.path,
              c.start,
              c.end,
            ]);
          }
        });
      }
      if (chapters.isNotEmpty) {
        await _backfillEpubChapterDocuments(bookId: bookId);
        await invalidateAnalysis(bookId);
      }
    });
  }

  Future<List<ChapterEntry>> chapters(
    int bookId, {
    int after = -1,
    int limit = 100,
  }) async {
    if (limit < 1 || limit > 200) throw RangeError.range(limit, 1, 200);
    final rows = await customSelect(
      '''SELECT * FROM chapters
      WHERE book_id=? AND ordinal>? ORDER BY ordinal LIMIT ?''',
      variables: [Variable(bookId), Variable(after), Variable(limit)],
    ).get();
    final policy = await filterPolicy(bookId);
    return rows.map((r) => _chapter(r, policy: policy)).toList();
  }

  /// Fetch a bounded selection by source offsets, independently of display
  /// windows. This also supports reverse selection after moving between windows.
  Future<SourceSelection> selection(int bookId, int base, int extent) async {
    await requireSourceAvailable(bookId);
    final from = base < extent ? base : extent;
    final to = base < extent ? extent : base;
    if (from < 0 || to <= from || to - from > 32768) {
      throw RangeError('每次选文需为 1–32768 UTF-16 单元，请缩短选区');
    }
    final rows = await customSelect(
      '''SELECT start,body FROM blocks
      WHERE book_id=? AND start>=COALESCE((SELECT start FROM blocks
        WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1),0)
      AND start<? ORDER BY start''',
      variables: [
        Variable(bookId),
        Variable(bookId),
        Variable(from),
        Variable(to),
      ],
    ).get();
    final text = StringBuffer();
    var cursor = from;
    for (final row in rows) {
      final start = row.read<int>('start');
      final body = row.read<String>('body');
      final localStart = (cursor - start).clamp(0, body.length);
      final localEnd = (to - start).clamp(localStart, body.length);
      if (start + localStart != cursor) throw StateError('原文区间不连续');
      text.write(body.substring(localStart, localEnd));
      cursor = start + localEnd;
    }
    if (cursor != to) throw RangeError('选区超出书籍范围');
    return SourceSelection(
      bookId,
      from,
      to,
      text.toString(),
      hidden: await filterRanges(bookId, from, to),
    );
  }

  Future<int> addBook(String title, String path, {String kind = 'text'}) =>
      transaction(() async {
        final id = await customInsert(
          'INSERT INTO books(title,path,state,kind) VALUES(?,?,?,?)',
          variables: [
            Variable(title),
            Variable(path),
            Variable(['text', 'comic'].contains(kind) ? 'importing' : 'ready'),
            Variable(kind),
          ],
        );
        await bookVersion(id);
        await ensureShelfMetadata(id);
        return id;
      });

  Future<void> addBlocks(int bookId, List<TextBlock> blocks) async {
    await batch((batch) {
      for (final block in blocks) {
        batch.customStatement(
          'INSERT INTO blocks(book_id,ordinal,start,body) VALUES(?,?,?,?)',
          [bookId, block.ordinal, block.start, block.text],
        );
      }
      if (blocks.isNotEmpty) {
        batch.customStatement('UPDATE books SET units=?, blocks=? WHERE id=?', [
          blocks.last.end,
          blocks.last.ordinal + 1,
          bookId,
        ]);
      }
    });
  }

  Future<void> setState(int bookId, String state) =>
      customStatement('UPDATE books SET state=? WHERE id=?', [state, bookId]);

  Future<List<BookEntry>> books() async {
    final rows = await customSelect(
      '''SELECT b.* FROM books b LEFT JOIN book_library m ON m.book_id=b.id
      WHERE COALESCE(m.trashed,0)=0 ORDER BY b.id DESC LIMIT 100''',
    ).get();
    return rows
        .map(
          (r) => BookEntry(
            r.read<int>('id'),
            r.read<String>('title'),
            r.read<String>('path'),
            r.read<int>('units'),
            r.read<int>('blocks'),
            r.read<String>('state'),
            r.read<String>('kind'),
          ),
        )
        .toList();
  }

  Future<ReadingWindow> window(
    int bookId,
    int first, {
    int count = 4,
    ChapterEntry? epubChapter,
  }) async {
    await requireSourceAvailable(bookId);
    if (count < 1 || count > 8) throw RangeError.range(count, 1, 8);
    final rows = await customSelect(
      '''SELECT ordinal,start,body FROM blocks
      WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT ?''',
      variables: [Variable(bookId), Variable(first), Variable(count)],
    ).get();
    final blocks = rows
        .map(
          (r) => TextBlock(
            r.read<int>('ordinal'),
            r.read<int>('start'),
            r.read<String>('body'),
          ),
        )
        .toList();
    final book = await customSelect(
      '''SELECT path FROM books WHERE id=? AND
      EXISTS(SELECT 1 FROM epub_format WHERE book_id=?)''',
      variables: [Variable(bookId), Variable(bookId)],
    ).getSingleOrNull();
    if (book != null && (blocks.isNotEmpty || epubChapter != null)) {
      final from = epubChapter == null
          ? blocks.first.start
          : (blocks.isEmpty ? epubChapter.start : blocks.first.start).clamp(
              epubChapter.start,
              epubChapter.end,
            );
      final to = epubChapter == null
          ? blocks.last.end
          : (blocks.isEmpty ? epubChapter.end : blocks.last.end).clamp(
              epubChapter.start,
              epubChapter.end,
            );
      final members = epubChapter == null
          ? ''
          : """ AND (EXISTS(SELECT 1 FROM epub_chapter_documents m
        WHERE m.book_id=epub_runs.book_id AND m.chapter_ordinal=? AND m.document=epub_runs.document)
        OR (document IS NULL AND image IS NULL))
        AND NOT (image IS NOT NULL AND start=end AND start=? AND EXISTS(
          SELECT 1 FROM epub_chapter_documents following WHERE following.book_id=epub_runs.book_id
          AND following.chapter_ordinal=? AND following.document=epub_runs.document))""";
      final runs = await customSelect(
        '''SELECT start,end,style,image,document FROM epub_runs
        WHERE book_id=? AND start>=COALESCE((SELECT start FROM epub_runs WHERE book_id=?
          AND start<? ORDER BY start DESC LIMIT 1),0) AND start<=? AND end>=?
        $members ORDER BY start,id''',
        variables: [
          Variable(bookId),
          Variable(bookId),
          Variable(from),
          Variable(to),
          Variable(from),
          if (epubChapter != null) ...[
            Variable(epubChapter.ordinal),
            Variable(epubChapter.end),
            Variable(epubChapter.ordinal + 1),
          ],
        ],
      ).get();
      return ReadingWindow(
        bookId,
        blocks,
        epubPath: book.read<String>('path'),
        links: await epubLinkSpans(
          bookId,
          from,
          to,
          chapterOrdinal: epubChapter?.ordinal,
        ),
        hidden: await filterRanges(bookId, from, to),
        presentation: runs
            .map(
              (r) => EpubRun(
                r.read<int>('start'),
                r.read<int>('end'),
                EpubStyle.decode(r.read<String>('style')),
                image: r.readNullable<String>('image'),
                document: r.readNullable<String>('document'),
              ),
            )
            .toList(),
      );
    }
    final markdown = await _markdownWindow(bookId, blocks);
    if (markdown != null) return markdown;
    return ReadingWindow(
      bookId,
      blocks,
      hidden: blocks.isEmpty
          ? const []
          : await filterRanges(bookId, blocks.first.start, blocks.last.end),
    );
  }

  Future<void> saveQuote(SourceSelection source) async {
    if (source.text.isEmpty || source.text.length > 32768) {
      throw ArgumentError('引用长度应为 1–32768 UTF-16 单元');
    }
    final canonical = await selection(source.bookId, source.start, source.end);
    if (canonical.text != source.text) throw StateError('选文与原文不匹配');
    await transaction(() async {
      final quoteId = await customInsert(
        'INSERT INTO quotes(book_id,start,end,body) VALUES(?,?,?,?)',
        variables: [
          Variable(source.bookId),
          Variable(source.start),
          Variable(source.end),
          Variable(source.text),
        ],
      );
      final now = DateTime.now().toUtc().toIso8601String();
      await customStatement(
        '''INSERT INTO reading_marks(book_id,kind,start,end,body,label,note,created,updated,quote_id)
          VALUES(?,'highlight',?,?,'','','',?,?,?)''',
        [source.bookId, source.start, source.end, now, now, quoteId],
      );
    });
  }

  Future<List<SourceSelection>> quotes(int bookId) async {
    final rows = await customSelect(
      'SELECT * FROM quotes WHERE book_id=? ORDER BY id DESC LIMIT 30',
      variables: [Variable(bookId)],
    ).get();
    final result = <SourceSelection>[];
    for (final r in rows) {
      result.add(
        await selection(bookId, r.read<int>('start'), r.read<int>('end')),
      );
    }
    return result;
  }

  Future<ReadingWindow> windowAt(
    int bookId,
    int sourceOffset, {
    int? endOffset,
  }) async {
    await requireSourceAvailable(bookId);
    final row = await customSelect(
      '''SELECT ordinal FROM blocks
      WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1''',
      variables: [Variable(bookId), Variable(sourceOffset)],
    ).getSingleOrNull();
    if (row == null) throw RangeError('没有对应的原文区间');
    final first = row.read<int>('ordinal');
    var count = defaultReadingWindowBlocks;
    if (endOffset != null) {
      if (endOffset <= sourceOffset) throw RangeError('引用区间不能为空');
      final end = await customSelect(
        '''SELECT ordinal FROM blocks
        WHERE book_id=? AND start<? ORDER BY start DESC LIMIT 1''',
        variables: [Variable(bookId), Variable(endOffset)],
      ).getSingle();
      count = end.read<int>('ordinal') - first + 1;
      // A long quote is highlighted over the visible subset; keep rendering
      // bounded rather than expanding layout to cover the complete quote.
      count = count.clamp(1, defaultReadingWindowBlocks);
    }
    return window(bookId, first, count: count);
  }
}
