import 'package:drift/drift.dart';
import 'package:characters/characters.dart';

import '../core/chapter_pattern.dart';
import '../core/chapter_segments.dart';
import '../core/epub_source.dart';
import '../core/ingest_worker.dart' show ImportCancelled;
import 'reader_store.dart';

class ChapterPreview {
  const ChapterPreview(
    this.book,
    this.pattern,
    this.caseSensitive,
    this.entries,
  );
  final BookEntry book;
  final String pattern;
  final bool caseSensitive;
  final List<ChapterEntry> entries;
}

class ChapterRuleJob {
  ChapterPatternWorker? _worker;
  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    _worker?.close();
  }

  Future<ChapterPreview> preview(
    ReaderStore store,
    BookEntry book,
    String pattern, {
    bool caseSensitive = false,
    int segmentUnits = 3000,
    bool Function()? isCancelled,
    void Function(int, int)? onProgress,
  }) async {
    if (book.kind != 'text' || book.path.toLowerCase().endsWith('.epub')) {
      throw StateError('此规则仅用于 TXT／Markdown，不替换 EPUB 自带目录');
    }
    if (book.units == 0) throw StateError('这本书没有可划分的正文');
    if (book.state != 'ready') throw StateError('请先完成书籍导入，再预览目录');
    if (_cancelled || isCancelled?.call() == true) throw ImportCancelled();
    final segments = AutomaticChapterSegments(targetUnits: segmentUnits);
    final worker = ChapterPatternWorker();
    _worker = worker;
    final lines = ChapterLines();
    final headings = <List<Object>>[];
    var ordinal = 0;
    Future<void> accept(List<List<Object>> rows) async {
      if (rows.isEmpty) return;
      headings.addAll(await worker.match(rows));
      if (headings.length > 20000) {
        throw const FormatException('标题超过 20000 个，请收紧匹配范围');
      }
    }

    try {
      await worker.start(pattern, caseSensitive: caseSensitive);
      while (ordinal < book.blocks) {
        if (_cancelled || isCancelled?.call() == true) throw ImportCancelled();
        final rows = await store
            .customSelect(
              'SELECT ordinal,start,body FROM blocks WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT 8',
              variables: [Variable(book.id), Variable(ordinal)],
            )
            .get();
        if (rows.isEmpty) throw StateError('原文块缺失');
        final batch = <List<Object>>[];
        for (final r in rows) {
          final start = r.read<int>('start');
          if (headings.isEmpty) segments.add(start, r.read<String>('body'));
          batch.addAll(lines.add(start, r.read<String>('body')));
        }
        await accept(batch);
        ordinal = rows.last.read<int>('ordinal') + 1;
        onProgress?.call(
          rows.last.read<int>('start') + rows.last.read<String>('body').length,
          book.units,
        );
      }
      await accept(lines.finish());
      if (_cancelled || isCancelled?.call() == true) throw ImportCancelled();
      if (headings.isEmpty && pattern == defaultChapterPattern) {
        segments.finish();
        if (segments.exceedsLimit) {
          throw StateError('自动分段超过 20000 个，请增大分段长度或使用更具体的标题规则');
        }
        final sections = segments.starts;
        return ChapterPreview(book, pattern, caseSensitive, [
          for (var i = 0; i < sections.length; i++)
            ChapterEntry(
              sections.length == 1 ? '正文' : '自动分段 ${i + 1}',
              '',
              sections[i],
              i + 1 < sections.length ? sections[i + 1] : book.units,
            ),
        ]);
      }
      if (headings.isEmpty) throw StateError('没有匹配到标题；原目录未改变');
      final entries = <ChapterEntry>[];
      if (headings.first[0] as int > 0) {
        entries.add(ChapterEntry('前言', '', 0, headings.first[0] as int));
      }
      for (var i = 0; i < headings.length; i++) {
        entries.add(
          ChapterEntry(
            headings[i][1] as String,
            '',
            headings[i][0] as int,
            i + 1 < headings.length ? headings[i + 1][0] as int : book.units,
          ),
        );
      }
      return ChapterPreview(
        book,
        pattern,
        caseSensitive,
        List.unmodifiable(entries),
      );
    } finally {
      worker.close();
      _worker = null;
    }
  }
}

extension ApplyChapterRules on ReaderStore {
  Future<bool> hasChapterUndo(int bookId) async =>
      await customSelect(
        'SELECT 1 FROM chapter_undo_meta WHERE book_id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull() !=
      null;

  Future<void> _saveChapterUndo(BookEntry book) async {
    if ((await chapters(book.id, limit: 1)).isEmpty) return;
    await customStatement('DELETE FROM chapter_undo WHERE book_id=?', [
      book.id,
    ]);
    await customStatement(
      '''INSERT INTO chapter_undo SELECT book_id,ordinal,title,path,start,end
      FROM chapters WHERE book_id=?''',
      [book.id],
    );
    await customStatement(
      'DELETE FROM epub_chapter_documents_undo WHERE book_id=?',
      [book.id],
    );
    await customStatement(
      '''INSERT INTO epub_chapter_documents_undo SELECT *
      FROM epub_chapter_documents WHERE book_id=?''',
      [book.id],
    );
    await customStatement(
      'INSERT OR REPLACE INTO chapter_undo_meta VALUES(?,?,?,?)',
      [book.id, book.path, book.units, book.blocks],
    );
  }

  Future<void> _syncChapterPosition(int bookId, {int? preferredOrdinal}) async {
    final saved = await readingState(bookId);
    final preferred = preferredOrdinal == null
        ? null
        : await customSelect(
            'SELECT * FROM chapters WHERE book_id=? AND ordinal=? AND start<=? AND end>=?',
            variables: [
              Variable(bookId),
              Variable(preferredOrdinal),
              Variable(saved.offset),
              Variable(saved.offset),
            ],
          ).getSingleOrNull();
    final current = preferred == null
        ? await chapterAt(bookId, saved.offset)
        : ChapterEntry(
            preferred.read<String>('title'),
            preferred.read<String>('path'),
            preferred.read<int>('start'),
            preferred.read<int>('end'),
            ordinal: preferred.read<int>('ordinal'),
          );
    await customStatement(
      'UPDATE reading_state SET chapter_ordinal=? WHERE book_id=?',
      [current?.ordinal, bookId],
    );
  }

  Future<bool> undoChapterPreview(BookEntry book) => transaction(() async {
    final meta = await customSelect(
      'SELECT * FROM chapter_undo_meta WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingleOrNull();
    if (meta == null) return false;
    final current = await customSelect(
      'SELECT * FROM books WHERE id=?',
      variables: [Variable(book.id)],
    ).getSingleOrNull();
    if (current == null ||
        current.read<String>('state') != 'ready' ||
        current.read<String>('kind') != 'text' ||
        book.kind != 'text' ||
        current.read<String>('path') != book.path ||
        current.read<int>('units') != book.units ||
        current.read<int>('blocks') != book.blocks ||
        meta.read<String>('source_path') != book.path ||
        meta.read<int>('units') != book.units ||
        meta.read<int>('blocks') != book.blocks) {
      throw StateError('原文版本已变化，未恢复旧目录');
    }
    final totals = await customSelect(
      'SELECT count(*) n,MAX(end) last FROM chapter_undo WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingle();
    final bad = await customSelect(
      '''SELECT 1 FROM (SELECT *,lag(end,1,0) OVER(ORDER BY ordinal) previous,
      row_number() OVER(ORDER BY ordinal)-1 expected FROM chapter_undo WHERE book_id=?)
      WHERE start<>previous OR end<start OR (end=start AND ?=0) OR end>? OR ordinal<>expected OR length(trim(title))=0 LIMIT 1''',
      variables: [
        Variable(book.id),
        Variable(book.path.toLowerCase().endsWith('.epub') ? 1 : 0),
        Variable(book.units),
      ],
    ).getSingleOrNull();
    if (totals.read<int>('n') < 1 ||
        totals.read<int>('n') > 20001 ||
        totals.readNullable<int>('last') != book.units ||
        bad != null) {
      throw StateError('旧目录不完整，未执行撤销');
    }
    await customStatement(
      'DELETE FROM epub_chapter_documents WHERE book_id=?',
      [book.id],
    );
    await customStatement(
      '''INSERT INTO epub_chapter_documents SELECT *
      FROM epub_chapter_documents_undo WHERE book_id=?''',
      [book.id],
    );
    await customStatement(
      'DELETE FROM epub_chapter_documents_undo WHERE book_id=?',
      [book.id],
    );
    await customStatement('DELETE FROM chapters WHERE book_id=?', [book.id]);
    await customStatement(
      'INSERT INTO chapters SELECT * FROM chapter_undo WHERE book_id=?',
      [book.id],
    );
    await customStatement('DELETE FROM chapter_undo WHERE book_id=?', [
      book.id,
    ]);
    await customStatement('DELETE FROM chapter_undo_meta WHERE book_id=?', [
      book.id,
    ]);
    await _syncChapterPosition(book.id);
    await invalidateAnalysis(book.id);
    return true;
  });

  Future<void> _validateChapterEdit(BookEntry book, ChapterEntry entry) async {
    final current = await customSelect(
      'SELECT * FROM books WHERE id=?',
      variables: [Variable(book.id)],
    ).getSingleOrNull();
    if (current == null ||
        book.kind != 'text' ||
        current.read<String>('kind') != 'text' ||
        current.read<String>('state') != 'ready' ||
        current.read<String>('path') != book.path ||
        current.read<int>('units') != book.units ||
        current.read<int>('blocks') != book.blocks) {
      throw StateError('原文或书籍状态已变化，请重新打开目录');
    }
    final row = await customSelect(
      'SELECT * FROM chapters WHERE book_id=? AND ordinal=?',
      variables: [Variable(book.id), Variable(entry.ordinal)],
    ).getSingleOrNull();
    final displayed = await chapters(
      book.id,
      after: entry.ordinal - 1,
      limit: 1,
    );
    if (row == null ||
        row.read<int>('start') != entry.start ||
        row.read<int>('end') != entry.end ||
        displayed.single.title != entry.title ||
        row.read<String>('path') != entry.path) {
      throw StateError('目录已变化，请重新选择章节');
    }
  }

  String _chapterTitle(String title) {
    final result = title.trim();
    if (result.isEmpty ||
        result.length > 512 ||
        result.runes.any((c) => c < 32 || c == 127)) {
      throw ArgumentError('章节标题须为 1–512 个字符，不含换行或控制符');
    }
    return result;
  }

  Future<void> renameChapter(
    BookEntry book,
    ChapterEntry entry,
    String title,
  ) => transaction(() async {
    final value = _chapterTitle(title);
    await _validateChapterEdit(book, entry);
    if (value == entry.title) return;
    await _saveChapterUndo(book);
    await customStatement(
      'UPDATE chapters SET title=? WHERE book_id=? AND ordinal=?',
      [value, book.id, entry.ordinal],
    );
    await invalidateAnalysis(book.id);
  });

  Future<void> splitChapter(
    BookEntry book,
    ChapterEntry entry,
    int offset,
    String nextTitle,
  ) => transaction(() async {
    final title = _chapterTitle(nextTitle);
    await _validateChapterEdit(book, entry);
    if (offset <= entry.start || offset >= entry.end) {
      throw ArgumentError('拆分位置必须位于本章内部');
    }
    if ((await imageRanges(
      book.id,
      offset,
      offset + 1,
    )).any((r) => r.start < offset && r.end > offset)) {
      throw ArgumentError('请在图片之前或之后的正文位置拆分');
    }
    final count = await customSelect(
      'SELECT COUNT(*) n FROM chapters WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingle();
    if (count.read<int>('n') >= 20001) throw StateError('章节数量已达上限');
    // Stored blocks end on character boundaries. Inspect only the containing
    // block, rather than loading a chapter or an entire large book.
    final block = await customSelect(
      'SELECT start,body FROM blocks WHERE book_id=? AND start<? ORDER BY start DESC LIMIT 1',
      variables: [Variable(book.id), Variable(offset)],
    ).getSingleOrNull();
    if (block == null) throw StateError('拆分位置缺少原文');
    var boundary = block.read<int>('start');
    for (final grapheme in block.read<String>('body').characters) {
      if (boundary >= offset) break;
      boundary += grapheme.length;
    }
    if (boundary != offset) throw ArgumentError('拆分位置不能位于表情或组合字符内部');
    final reading = await readingState(book.id);
    final oldOrdinal = reading.chapterOrdinal;
    final nextOrdinal = oldOrdinal == null
        ? null
        : oldOrdinal > entry.ordinal
        ? oldOrdinal + 1
        : oldOrdinal == entry.ordinal && reading.offset >= offset
        ? oldOrdinal + 1
        : oldOrdinal;
    await _saveChapterUndo(book);
    if (book.path.toLowerCase().endsWith('.epub')) {
      await splitEpubChapterDocuments(book.id, entry, offset);
    }
    await customStatement(
      'UPDATE chapters SET ordinal=-ordinal-1 WHERE book_id=? AND ordinal>?',
      [book.id, entry.ordinal],
    );
    await customStatement(
      'UPDATE chapters SET ordinal=-ordinal WHERE book_id=? AND ordinal<0',
      [book.id],
    );
    await customStatement(
      'UPDATE chapters SET end=? WHERE book_id=? AND ordinal=?',
      [offset, book.id, entry.ordinal],
    );
    await customStatement('INSERT INTO chapters VALUES(?,?,?,?,?,?)', [
      book.id,
      entry.ordinal + 1,
      title,
      entry.path,
      offset,
      entry.end,
    ]);
    await _syncChapterPosition(book.id, preferredOrdinal: nextOrdinal);
    await invalidateAnalysis(book.id);
  });

  Future<void> mergeChapterWithNext(
    BookEntry book,
    ChapterEntry entry,
  ) => transaction(() async {
    await _validateChapterEdit(book, entry);
    final next = await chapters(book.id, after: entry.ordinal, limit: 1);
    if (next.isEmpty ||
        next.single.start != entry.end ||
        next.single.ordinal != entry.ordinal + 1) {
      throw StateError('没有可合并的相邻下一章');
    }
    final oldOrdinal = (await readingState(book.id)).chapterOrdinal;
    final nextOrdinal = oldOrdinal == null
        ? null
        : oldOrdinal == next.single.ordinal
        ? entry.ordinal
        : oldOrdinal > next.single.ordinal
        ? oldOrdinal - 1
        : oldOrdinal;
    await _saveChapterUndo(book);
    await customStatement(
      '''INSERT OR IGNORE INTO epub_chapter_documents
      SELECT book_id,?,document FROM epub_chapter_documents WHERE book_id=? AND chapter_ordinal=?''',
      [entry.ordinal, book.id, next.single.ordinal],
    );
    await customStatement(
      'DELETE FROM epub_chapter_documents WHERE book_id=? AND chapter_ordinal=?',
      [book.id, next.single.ordinal],
    );
    await shiftEpubChapterDocuments(book.id, next.single.ordinal, -1);
    await customStatement(
      'DELETE FROM chapters WHERE book_id=? AND ordinal=?',
      [book.id, next.single.ordinal],
    );
    await customStatement(
      'UPDATE chapters SET end=? WHERE book_id=? AND ordinal=?',
      [next.single.end, book.id, entry.ordinal],
    );
    await customStatement(
      'UPDATE chapters SET ordinal=-ordinal-1 WHERE book_id=? AND ordinal>?',
      [book.id, next.single.ordinal],
    );
    await customStatement(
      'UPDATE chapters SET ordinal=-ordinal-2 WHERE book_id=? AND ordinal<0',
      [book.id],
    );
    await _syncChapterPosition(book.id, preferredOrdinal: nextOrdinal);
    await invalidateAnalysis(book.id);
  });

  Future<void> applyChapterPreview(ChapterPreview preview) =>
      transaction(() async {
        if (preview.book.kind != 'text' ||
            preview.book.path.toLowerCase().endsWith('.epub')) {
          throw StateError('此操作仅用于 TXT／Markdown 目录');
        }
        final book = await customSelect(
          'SELECT path,units,blocks,state FROM books WHERE id=?',
          variables: [Variable(preview.book.id)],
        ).getSingleOrNull();
        if (book == null ||
            book.read<String>('path') != preview.book.path ||
            book.read<int>('units') != preview.book.units ||
            book.read<int>('blocks') != preview.book.blocks ||
            book.read<String>('state') != 'ready') {
          throw StateError('书籍状态或原文已变化，请重新预览');
        }
        if (preview.entries.isEmpty || preview.entries.length > 20001) {
          throw StateError('目录预览无效');
        }
        var cursor = 0;
        for (final e in preview.entries) {
          if (e.start != cursor ||
              e.end <= e.start ||
              e.end > preview.book.units ||
              e.path.isNotEmpty ||
              e.title.trim().isEmpty ||
              e.title.length > 512) {
            throw StateError('目录区间不连续');
          }
          cursor = e.end;
        }
        if (cursor != preview.book.units) throw StateError('目录未覆盖全文');
        await _saveChapterUndo(preview.book);
        await customStatement('DELETE FROM chapters WHERE book_id=?', [
          preview.book.id,
        ]);
        await addChapters(preview.book.id, preview.entries);
        await _syncChapterPosition(preview.book.id);
      });
}
