import 'dart:convert';

import '../ai/models.dart';

import 'package:drift/drift.dart' show Variable;

import '../ai/repository.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import '../data/pdf_options.dart';
import 'attachment.dart';

/// Read-only checks: no key lookup, request construction or quota reservation.
class IdeaAttachmentAccess {
  IdeaAttachmentAccess(
    this.ai, {
    required this.checkSource,
    this.scopeRevision,
  });
  final AiRepository ai;
  final Future<void> Function(SourceSelection, CompanionSettings) checkSource;
  final Object? Function()? scopeRevision;

  Future<void> check(
    IdeaAttachment item,
    CompanionSettings settings, {
    bool Function()? cancelled,
    bool forDispatch = false,
  }) async {
    void active() {
      if (cancelled?.call() ?? false) throw StateError('上下文检查已停止');
    }

    active();
    item.validate();
    if (forDispatch) await ai.store.requireAiOriginalAllowed(item.bookId);
    final deleted = await ai.store
        .customSelect(
          'SELECT trashed FROM book_library WHERE book_id=?',
          variables: [Variable(item.bookId)],
        )
        .getSingleOrNull();
    active();
    if (deleted != null && deleted.read<int>('trashed') != 0) {
      throw StateError('上下文所属书籍在回收站中，请先恢复');
    }
    final policy = await ai.store.filterPolicy(item.bookId);
    active();
    if (policy.version != item.filterVersion) {
      throw StateError('过滤规则已变化，请按当前规则刷新或重新附带这项上下文');
    }
    if (item.kind == 'original') {
      final source = await ai.store.selection(
        item.bookId,
        item.start,
        item.end,
      );
      active();
      if (source.start != item.start ||
          source.end != item.end ||
          IdeaAttachment.hash(source.text) != item.sourceHash ||
          source.displayText != item.text) {
        throw StateError('附带原文与当前不可变来源不匹配');
      }
      if (settings.strict) await checkSource(source, settings);
      active();
      return;
    }
    final origin = await ai.byId(item.explanationId!);
    active();
    if (origin == null ||
        origin.source.bookId != item.bookId ||
        origin.source.start != item.start ||
        origin.source.end != item.end ||
        IdeaAttachment.hash(origin.source.text) != item.sourceHash) {
      throw StateError('附带的旧 AI 解读出处缺失或不匹配');
    }
    await checkExplanation(
      origin,
      settings,
      cancelled: cancelled,
      forDispatch: forDispatch,
    );
  }

  Future<void> checkExplanation(
    AiExplanation origin,
    CompanionSettings settings, {
    bool Function()? cancelled,
    bool forDispatch = false,
  }) async {
    void active() {
      if (cancelled?.call() ?? false) throw StateError('上下文检查已停止');
    }

    active();
    if (forDispatch) {
      for (final source in [
        origin.source,
        ...await ai.provenanceFor(origin, requireStrict: false),
      ]) {
        await ai.store.requireAiOriginalAllowed(source.bookId);
        active();
      }
    }
    await ai.validateFilteredHistory(origin);
    active();
    if (!settings.strict) return;
    if (!origin.settings.strict) throw StateError('这项上下文来自非严格模式 AI 解读');
    final sources = [
      origin.source,
      ...await ai.provenanceFor(origin),
    ].where((s) => s.end > s.start).toList();
    if (sources.isEmpty) throw StateError('这项 AI 解读没有可核验的原文出处');
    for (final source in sources) {
      active();
      final current = await ai.store.selection(
        source.bookId,
        source.start,
        source.end,
      );
      if (current.text != source.text) throw StateError('AI 解读的原文出处已变化');
      await checkSource(source, settings);
    }
    active();
  }

  Future<String?> warning(
    IdeaAttachment item,
    CompanionSettings settings, {
    bool Function()? cancelled,
  }) async {
    try {
      await check(item, settings, cancelled: cancelled);
      return null;
    } on StateError catch (error) {
      return '${error.message}；旧上下文默认折叠';
    } catch (_) {
      return '上下文出处无法核验，旧内容默认折叠';
    }
  }
}

/// A closed book has no live viewport permission. Strict cross-book tasks use
/// actual stable reading evidence and the saved position; later historical
/// reading is included only when that book has explicitly enabled it.
Future<void> checkDetachedIdeaSource(
  ReaderStore store,
  SourceSelection source,
  CompanionSettings settings,
) async {
  await store.requireSourceAvailable(source.bookId);
  if (!settings.strict) return;
  final position = await _savedSourcePosition(store, source.bookId);
  if (!await store.permitsSource(
    source.bookId,
    SourceRange(source.start, source.end),
    visible: const [],
    position: position,
    historical: settings.historicalRead,
  )) {
    throw StateError('这段出处超出来源书当前允许的已读范围');
  }
}

/// PDF bookmarks are physical page anchors, not reading_state text offsets.
/// Without a live viewport, only actual read text before that page is allowed.
/// A page's geometric fraction cannot safely be converted to text coordinates.
Future<int> _savedSourcePosition(ReaderStore store, int bookId) async {
  final row = await store
      .customSelect(
        'SELECT b.kind,o.config FROM books b LEFT JOIN reading_options o ON o.book_id=b.id WHERE b.id=?',
        variables: [Variable(bookId)],
      )
      .getSingleOrNull();
  if (row == null) throw StateError('上下文所属书籍不存在');
  if (row.read<String>('kind') != 'pdf') {
    return (await store.readingState(bookId)).offset;
  }
  final index = await store.pdfIndexState(bookId);
  if (index == null) return 0;
  final raw = row.readNullable<String>('config');
  final config = raw == null
      ? const <String, dynamic>{}
      : jsonDecode(raw) as Map;
  final anchor = PdfPosition.fromJson(
    config['pdfAnchor'] as Map? ?? {'page': config['pdfPage'] as int? ?? 0},
  );
  if (!anchor.validFor(index.pages)) throw StateError('PDF 保存位置无效');
  // An unindexed saved page supplies no text boundary; never guess a stride.
  return (await store.pdfPage(bookId, anchor.page))?.start ?? 0;
}

/// Only a live checker can grant visible-page permission. A closed book has
/// no viewport; continuous old read coverage must never extend its bookmark.
Future<void> checkIdeaSourceAcrossBooks(
  ReaderStore store,
  SourceSelection source,
  CompanionSettings settings, {
  required Future<void> Function(SourceSelection, CompanionSettings) liveCheck,
}) async {
  await store.requireSourceAvailable(source.bookId);
  if (!settings.strict) return;
  try {
    await liveCheck(source, settings);
    return;
  } on StateError {
    // Closed books can still contain permitted text before their bookmark.
  }
  await checkDetachedIdeaSource(store, source, settings);
}
