import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart' show Variable;

import '../ai/models.dart';
import '../ai/repository.dart';
import '../analysis/source_packets.dart';
import '../core/epub_source.dart';
import '../core/material_evidence.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';

typedef ReportAllowedRanges = Future<List<SourceRange>> Function(
  int,
  CompanionSettings,
);

class ReportCoverageCancelled implements Exception {
  const ReportCoverageCancelled();
}

class _CoverageScan extends AnalysisScan {
  _CoverageScan(this.externalCheck);
  final void Function() externalCheck;
  @override
  void check() {
    super.check();
    externalCheck();
  }
}

class ReportCoverageGap {
  const ReportCoverageGap(
    this.ordinal,
    this.title,
    this.missingUnits,
    this.ranges,
    this.rangeCount,
  );
  final int? ordinal;
  final String title;
  final int missingUnits, rangeCount;
  final List<SourceRange> ranges;
}

class ReportCoveragePage {
  const ReportCoveragePage({
    required this.page,
    required this.chapters,
    required this.missingChapters,
    required this.outsideScopeChapters,
    required this.eligibleUnits,
    required this.coveredUnits,
    required this.items,
  });
  final int page,
      chapters,
      missingChapters,
      outsideScopeChapters,
      eligibleUnits,
      coveredUnits;
  final List<ReportCoverageGap> items;
  int get missingUnits => eligibleUnits - coveredUnits;
  bool get hasNext => (page + 1) * 20 < missingChapters;
}

/// Source metadata and completed evidence use keyset pages. Current permitted
/// source is projected in <=8192-unit local windows to exclude filters, spaces
/// and image markers; no body is returned and no book-sized body is assembled.
class ReportCoverageReader {
  ReportCoverageReader(
    this.repository, {
    required this.material,
    required this.canUse,
    this.allowedRanges,
  });
  final AiRepository repository;
  final Future<MaterialEvidence> Function(int) material;
  final Future<bool> Function(SourceSelection, CompanionSettings) canUse;
  final ReportAllowedRanges? allowedRanges;
  ReaderStore get store => repository.store;

  Future<List<SourceRange>> _allowed(
    int book,
    int units,
    CompanionSettings settings,
  ) async {
    if (!settings.strict) return [SourceRange(0, units)];
    if (allowedRanges == null) {
      throw StateError('严格模式需要当前可见及已读允许区间快照，不能用全部历史已读范围猜测；请返回阅读页面后重试');
    }
    final candidates = await allowedRanges!(book, settings);
    return mergeRanges([
      for (final r in candidates)
        if (r.start >= 0 && r.end <= units && r.end > r.start) r,
    ]);
  }

  Future<String> _outputsSignature(int book) async {
    final rows = await store
        .customSelect(
          '''SELECT count(*) n,COALESCE(max(o.id),0) latest,
      COALESCE(sum(o.status='complete'),0) complete,
      (SELECT count(*) FROM removed_generated WHERE book_id=?) removed
      FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id
      JOIN analysis_jobs j ON j.id=s.job_id WHERE j.book_id=?''',
          variables: [Variable(book), Variable(book)],
        )
        .getSingle();
    return jsonEncode(rows.data);
  }

  Stream<SourceRange> _completed(
    int book,
    int revision,
    CompanionSettings settings,
    void Function() check,
  ) async* {
    var start = -1, end = -1, id = 0;
    SourceRange? pending;
    while (true) {
      check();
      final rows = await store
          .customSelect(
            '''SELECT o.id,s.start,s.end FROM analysis_outputs o
        JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id
        WHERE j.book_id=? AND j.revision=? AND j.status!='stale' AND o.status='complete'
        AND (s.start,s.end,o.id)>(?,?,?)
        AND NOT EXISTS(SELECT 1 FROM removed_generated g WHERE g.kind='analysis_output' AND g.row_id=o.id)
        ORDER BY s.start,s.end,o.id LIMIT 20''',
            variables: [
              Variable(book),
              Variable(revision),
              Variable(start),
              Variable(end),
              Variable(id),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        check();
        start = row.read<int>('start');
        end = row.read<int>('end');
        id = row.read<int>('id');
        try {
          final evidence = await material(id), source = evidence.source;
          if (source.bookId != book ||
              source.start != start ||
              source.end != end ||
              (settings.strict && !await canUse(source, settings))) {
            continue;
          }
        } on StateError {
          continue;
        } on FormatException {
          continue;
        }
        if (pending != null && start <= pending.end) {
          pending = SourceRange(pending.start, math.max(pending.end, end));
        } else {
          if (pending != null) yield pending;
          pending = SourceRange(start, end);
        }
      }
    }
    if (pending != null) yield pending;
  }

  Stream<ChapterEntry> _chapters(
    int book,
    int units,
    void Function() check,
  ) async* {
    var after = -1, found = false;
    while (true) {
      check();
      final rows = await store
          .customSelect(
            'SELECT ordinal,title,start,end FROM chapters WHERE book_id=? AND ordinal>? ORDER BY ordinal LIMIT 100',
            variables: [Variable(book), Variable(after)],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        found = true;
        after = row.read<int>('ordinal');
        yield ChapterEntry(
          row.read<String>('title'),
          '',
          row.read<int>('start'),
          row.read<int>('end'),
          ordinal: after,
        );
      }
    }
    if (!found) yield ChapterEntry('正文', '', 0, units);
  }

  Future<ReportCoveragePage> page(
    int book, {
    int page = 0,
    bool Function()? cancelled,
    void Function(int)? onProgress,
  }) async {
    if (page < 0) throw ArgumentError('缺口页码无效');
    void check() {
      if (cancelled?.call() == true) throw const ReportCoverageCancelled();
    }

    check();
    await store.requireAiOriginalAllowed(book);
    final snapshot = await AnalysisSources(store)
        .snapshot(book, _CoverageScan(check));
    final settings = await repository.settings(book),
        settingsJson = jsonEncode((await repository.settings(book)).toJson());
    final allowed = await _allowed(book, snapshot.book.units, settings),
        signature = await _outputsSignature(book);
    final policy = await store.filterPolicy(book);
    final completed = StreamIterator(
      _completed(book, snapshot.revision, settings, check),
    );
    var hasCoverage = await completed.moveNext(),
        total = 0,
        missing = 0,
        outside = 0,
        eligible = 0,
        covered = 0;
    final items = <ReportCoverageGap>[];
    try {
      await for (final chapter in _chapters(book, snapshot.book.units, check)) {
        check();
        total++;
        onProgress?.call(total);
        final intervals = [
          for (final r in allowed)
            if (r.end > chapter.start && r.start < chapter.end)
              SourceRange(
                math.max(r.start, chapter.start),
                math.min(r.end, chapter.end),
              ),
        ];
        if (intervals.isEmpty) {
          outside++;
          continue;
        }
        var unitsMissing = 0, rangesMissing = 0, lastGapEnd = -1;
        final samples = <SourceRange>[];
        void gap(int a, int b) {
          if (b <= a) return;
          unitsMissing += b - a;
          if (a != lastGapEnd) {
            rangesMissing++;
            if (samples.length < 3) samples.add(SourceRange(a, b));
          } else if (samples.isNotEmpty && samples.last.end == a) {
            samples[samples.length - 1] = SourceRange(samples.last.start, b);
          }
          lastGapEnd = b;
        }

        for (final interval in intervals) {
          for (var a = interval.start; a < interval.end;) {
            check();
            final z = math.min(interval.end, a + 8192),
                source = await store.selection(book, a, z);
            final excluded = [
              ...source.hidden,
              ...await store.imageRanges(book, a, z),
              for (final match in RegExp(r'\s+').allMatches(source.text))
                SourceRange(a + match.start, a + match.end),
            ];
            for (final part in subtractRanges([SourceRange(a, z)], excluded)) {
              eligible += part.end - part.start;
              var cursor = part.start;
              while (hasCoverage && completed.current.end <= cursor) {
                hasCoverage = await completed.moveNext();
              }
              while (hasCoverage && completed.current.start < part.end) {
                final range = completed.current;
                gap(cursor, math.min(range.start, part.end));
                final hi = math.min(range.end, part.end),
                    lo = math.max(cursor, range.start);
                if (hi > lo) covered += hi - lo;
                cursor = math.max(cursor, hi);
                if (range.end <= part.end) {
                  hasCoverage = await completed.moveNext();
                } else {
                  break;
                }
              }
              gap(cursor, part.end);
            }
            a = z;
          }
        }
        if (unitsMissing > 0) {
          if (missing >= page * 20 && items.length < 20) {
            // A title is shown only for a chapter intersecting permitted text;
            // filtered title fragments never reappear in the local preview.
            final title = policy.redact(chapter.title).trim();
            items.add(
              ReportCoverageGap(
                chapter.ordinal,
                title.isEmpty ? '已过滤的章节标题' : title,
                unitsMissing,
                List.unmodifiable(samples),
                rangesMissing,
              ),
            );
          }
          missing++;
        }
      }
      check();
      await AnalysisSources(store).validate(snapshot, _CoverageScan(check));
      final latestAllowed = await _allowed(
        book,
        snapshot.book.units,
        await repository.settings(book),
      );
      if (jsonEncode((await repository.settings(book)).toJson()) !=
              settingsJson ||
          jsonEncode([
                for (final r in latestAllowed) [r.start, r.end],
              ]) !=
              jsonEncode([
                for (final r in allowed) [r.start, r.end],
              ]) ||
          await _outputsSignature(book) != signature) {
        throw StateError('解析资料或允许范围在统计期间变化，请刷新缺口');
      }
      return ReportCoveragePage(
        page: page,
        chapters: total,
        missingChapters: missing,
        outsideScopeChapters: outside,
        eligibleUnits: eligible,
        coveredUnits: covered,
        items: List.unmodifiable(items),
      );
    } finally {
      await completed.cancel();
    }
  }
}
