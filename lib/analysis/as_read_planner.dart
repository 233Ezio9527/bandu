import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../ai/models.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';

class AnalysisReadingView {
  const AnalysisReadingView({
    required this.bookId,
    required this.position,
    required this.visible,
    required this.active,
    required this.idle,
  });
  final int bookId, position;
  final List<SourceRange> visible;
  final bool active, idle;

  List<SourceRange> allowed(CompanionSettings settings, int units) =>
      !settings.strict || settings.historicalRead
      ? [SourceRange(0, units)]
      : mergeRanges([
          if (position > 0) SourceRange(0, position.clamp(0, units)),
          ...visible,
        ]);
}

/// A bounded admission plan, separate from actual API dispatch. At most 64
/// already-readable segment IDs enter one batch; later read marks cannot add
/// segments to that batch. Every dispatched packet is checked again.
class AsReadPlanner {
  AsReadPlanner(this.store);
  final ReaderStore store;

  Future<({bool full, int units})> _readInfo(
    int book,
    int start,
    int end,
    List<SourceRange> allowed,
  ) async {
    final source = await store.selection(book, start, end);
    final read = await store.readRanges(book, start, end);
    final intersections = <SourceRange>[];
    for (final r in read) {
      for (final a in allowed) {
        final begin = math.max(start, math.max(r.start, a.start));
        final finish = math.min(end, math.min(r.end, a.end));
        if (finish > begin) intersections.add(SourceRange(begin, finish));
      }
    }
    final allowedRead = mergeRanges(intersections);
    final whitespace = [
      for (final m in RegExp(r'\s+').allMatches(source.text))
        SourceRange(start + m.start, start + m.end),
    ];
    return (
      full: coversRange([
        ...allowedRead,
        ...source.hidden,
        ...whitespace,
      ], SourceRange(start, end)),
      units: subtractRanges(
        allowedRead,
        source.hidden,
      ).fold(0, (sum, r) => sum + r.end - r.start),
    );
  }

  Future<bool> permits(
    StoredAnalysisJob job,
    SourceSelection source,
    AnalysisReadingView view,
    CompanionSettings settings,
  ) async {
    if (!view.active || view.bookId != job.bookId) return false;
    return (await _readInfo(
      job.bookId,
      source.start,
      source.end,
      view.allowed(settings, job.units),
    )).full;
  }

  Future<List<int>> plan(
    StoredAnalysisJob job,
    AnalysisReadingView view,
    CompanionSettings settings, {
    required bool Function() cancelled,
    bool retryFailed = false,
  }) async {
    if (job.mode != 'asRead' ||
        !view.active ||
        !view.idle ||
        view.bookId != job.bookId ||
        cancelled()) {
      return [];
    }
    final allowed = view.allowed(settings, job.units);
    if (allowed.isEmpty) return [];
    final ceiling = allowed.map((r) => r.end).reduce((a, b) => a > b ? a : b);
    final ready = <int>[];
    var after = -1,
        readUnits = 0,
        chapterReady = false,
        checkedAnyChapter = false;
    int? checkedChapter;
    while (!cancelled()) {
      final rows = await store
          .customSelect(
            '''SELECT s.* FROM analysis_segments s
        WHERE s.job_id=? AND s.status=? AND s.ordinal>? AND s.start<?
        AND COALESCE((SELECT r.end FROM read_ranges r
          WHERE r.book_id=? AND r.start<s.end ORDER BY r.start DESC LIMIT 1),0)>s.start
        ORDER BY s.ordinal LIMIT 64''',
            variables: [
              Variable(job.id),
              Variable(retryFailed ? 'failed' : 'pending'),
              Variable(after),
              Variable(ceiling),
              Variable(job.bookId),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      final chapterCandidates = <int?>[];
      for (final row in rows) {
        if (cancelled()) return [];
        final segment = StoredAnalysisSegment(row);
        after = segment.ordinal;
        final info = await _readInfo(
          job.bookId,
          segment.start,
          segment.end,
          allowed,
        );
        readUnits += info.units;
        if (info.full && ready.length < 64) ready.add(segment.id);
        if (info.full && !chapterCandidates.contains(segment.chapterOrdinal)) {
          chapterCandidates.add(segment.chapterOrdinal);
        }
      }
      if (retryFailed) {
        if (ready.length >= 64) break;
        continue;
      }
      if (ready.isNotEmpty && readUnits >= 3000) break;
      // Check chapter completion only when the unit threshold did not already
      // qualify. A fully read, very large chapter must not be rescanned merely
      // to admit its first bounded batch.
      for (final chapter in chapterCandidates) {
        if (checkedAnyChapter && chapter == checkedChapter) continue;
        checkedChapter = chapter;
        checkedAnyChapter = true;
        chapterReady = await _chapterRead(job, chapter, allowed, cancelled);
        if (chapterReady) break;
      }
      if (ready.isNotEmpty && chapterReady) break;
    }
    return !cancelled() && (retryFailed || readUnits >= 3000 || chapterReady)
        ? ready
        : [];
  }

  Future<bool> _chapterRead(
    StoredAnalysisJob job,
    int? chapter,
    List<SourceRange> allowed,
    bool Function() cancelled,
  ) async {
    var after = -1;
    while (!cancelled()) {
      final rows = await store
          .customSelect(
            '''SELECT start,end,ordinal,status
        FROM analysis_segments WHERE job_id=? AND chapter_ordinal IS ?
        AND ordinal>? ORDER BY ordinal LIMIT 32''',
            variables: [Variable(job.id), Variable(chapter), Variable(after)],
          )
          .get();
      if (rows.isEmpty) return true;
      for (final row in rows) {
        if (cancelled()) return false;
        after = row.read<int>('ordinal');
        if (row.read<String>('status') == 'skipped') continue;
        if (!(await _readInfo(
          job.bookId,
          row.read<int>('start'),
          row.read<int>('end'),
          allowed,
        )).full) {
          return false;
        }
      }
    }
    return false;
  }
}
