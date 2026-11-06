import 'dart:convert';

import '../ai/models.dart';
import '../ai/repository.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import 'repository.dart';
import 'attachment.dart';
import 'attachment_access.dart';
import 'cross_book_scope.dart';
import 'summary_context.dart';
import 'reader_edit_origin.dart';

import 'package:drift/drift.dart' show Variable;

/// Old or damaged snapshots can still be revealed as AI text, but malformed
/// metadata must not cause the history viewer to cast arbitrary JSON values.
/// Set [readerEditOriginVerified] only after runWarning returned no warning for
/// this current snapshot; the synchronous projection cannot authenticate SQLite.
Map<String, dynamic> historyDisplaySnapshot(
  IdeaRun run, {
  bool readerEditOriginVerified = false,
}) {
  final empty = <String, dynamic>{
    'notes': <Map<String, dynamic>>[],
    'summaryEdit': null,
    'readerEditOnly': false,
  };
  if (run.snapshot.length > 256000) return empty;
  try {
    final value = jsonDecode(run.snapshot);
    if (value is! Map) return empty;
    final notes = value['notes'];
    if (notes is List) {
      empty['notes'] = [
        for (final note in notes.whereType<Map>().take(20))
          if (note['id'] is int &&
              note['body'] is String &&
              (note['body'] as String).length <= 8000 &&
              (note['excerpt'] == null || note['excerpt'] is String) &&
              ((note['excerpt'] ?? '') as String).length <= 8000)
            <String, dynamic>{
              'id': note['id'],
              'book': note['book'],
              'body': note['body'],
              'excerpt': note['excerpt'] ?? '',
              'attachments': IdeaAttachment.decode(
                note['attachments'],
                ownerBookId: note['book'] as int?,
                hasLegacy: note['explanation'] != null,
                legacyUnits: ((note['excerpt'] ?? '') as String).length,
              ).map((item) => item.toJson()).toList(),
            },
      ];
    }
    final edit = value['summaryEdit'];
    if (edit is Map &&
        edit['id'] is int &&
        edit['body'] is String &&
        (edit['body'] as String).length <= 64000) {
      empty['summaryEdit'] = <String, dynamic>{
        'id': edit['id'],
        'body': edit['body'],
      };
    }
    if (readerEditOriginVerified && readerEditOriginRequested(run)) {
      validateReaderEditOriginShape(run);
      empty['readerEditOnly'] = true;
    }
    return empty;
  } catch (_) {
    return empty;
  }
}

/// Read-only display checks. Deliberately independent of key lookup, request
/// creation, quota reservations and paid generation.
class IdeaHistoryAccess {
  IdeaHistoryAccess(
    this.repository,
    this.ai, {
    required this.checkSource,
    required this.scopeRevision,
  });
  final IdeaRepository repository;
  final AiRepository ai;
  final Future<void> Function(SourceSelection, CompanionSettings) checkSource;
  final Object? Function() scopeRevision;

  /// Explicit reader edits can start a fresh branch after their AI original was
  /// removed. Only the retained notes and actual saved edit receive permission.
  Future<String?> summaryEditWarning(
    IdeaRun run,
    int editId, {
    bool Function()? cancelled,
  }) async {
    final revision = scopeRevision();
    try {
      if (cancelled?.call() ?? false) {
        return '检查已停止';
      }
      final current = await repository.run(run.id);
      final edit = await ai.store.summaryEdit(editId);
      if (current == null ||
          current.bookId != run.bookId ||
          current.kind != 'summary' ||
          current.ideaId != null ||
          current.snapshot != run.snapshot ||
          edit == null ||
          edit.runId != current.id) {
        return '所选总结或整理稿无法核验，请重新选择';
      }
      if (!await ai.store.generatedRemoved('idea_run', current.id)) {
        return await runWarning(current, cancelled: cancelled);
      }
      final notes = summarySnapshotNotes(current);
      var budget = 24000 - edit.body.length;
      final detached = notes.any((note) => note.bookId != current.bookId);
      for (final note in notes) {
        if (cancelled?.call() ?? false) {
          return '检查已停止';
        }
        budget -=
            note.title.length +
            note.body.length +
            note.excerpt.length +
            note.attachments.fold<int>(
              0,
              (sum, item) => sum + item.text.length,
            );
        if (budget < 0) {
          return '本次原始点子与整理稿超过 24000 字符，请减少内容';
        }
        final owner = await ai.store
            .customSelect(
              'SELECT b.id FROM books b LEFT JOIN book_library m ON m.book_id=b.id WHERE b.id=? AND COALESCE(m.trashed,0)=0',
              variables: [Variable(note.bookId)],
            )
            .getSingleOrNull();
        if (owner == null) {
          return '来源书已不存在或在回收站中，请先恢复';
        }
        final warning = await _note(
          note.snapshot(),
          note.bookId,
          await ai.settings(note.bookId),
          cancelled: cancelled,
          detached: detached,
        );
        if (warning != null) {
          return warning;
        }
      }
      if (revision != scopeRevision()) {
        return '阅读范围已变化，请重新检查来源';
      }
      final latestEdit = await ai.store.summaryEdit(edit.id);
      if (latestEdit == null ||
          latestEdit.body != edit.body ||
          latestEdit.created != edit.created ||
          latestEdit.runId != edit.runId) {
        return '所选整理稿发生变化，请重新选择';
      }
      return null;
    } catch (_) {
      return '原始点子或整理稿无法按当前范围核验';
    }
  }

  Future<String?> noteWarning(Idea note, {bool Function()? cancelled}) async {
    if (cancelled?.call() ?? false) return '检查已停止';
    final revision = scopeRevision();
    try {
      final settings = await ai.settings(note.bookId);
      final warning = await _note(
        note.snapshot(),
        note.bookId,
        settings,
        cancelled: cancelled,
      );
      return revision == scopeRevision() ? warning : '阅读范围已变化，请重新检查来源';
    } catch (_) {
      return '来源缺失或无法核验，带入的旧 AI 解读默认折叠';
    }
  }

  Future<String?> runWarning(IdeaRun run, {bool Function()? cancelled}) async {
    if (cancelled?.call() ?? false) return '检查已停止';
    final revision = scopeRevision();
    try {
      await ai.store.requireGeneratedAvailable('idea_run', run.id);
      final settings = await ai.settings(run.bookId);
      final filter = (await ai.store.filterPolicy(run.bookId)).version;
      final initialScope = crossBookScope(
        jsonDecode(run.snapshot) as Map,
        run.bookId,
      );
      var node = run;
      final seen = <int>{};
      while (true) {
        if (cancelled?.call() ?? false) return '检查已停止';
        if (!seen.add(node.id) ||
            seen.length > 256 ||
            node.bookId != run.bookId ||
            node.ideaId != run.ideaId ||
            node.kind != run.kind ||
            node.snapshot.length > 256000) {
          return '历史分支来源不完整，内容默认折叠';
        }
        if (settings.strict &&
            !CompanionSettings.decode(node.settings).strict) {
          return '此分支包含非严格模式记录，可能透露后文';
        }
        final snapshot = jsonDecode(node.snapshot);
        if (snapshot is! Map ||
            snapshot['notes'] is! List ||
            (snapshot['notes'] as List).isEmpty ||
            (snapshot['notes'] as List).length > 20) {
          return '历史来源快照无法核验，内容默认折叠';
        }
        if ((snapshot['filterVersion'] ?? '') != filter) {
          return '此分支使用旧过滤规则，可能包含已过滤内容或过期资料';
        }
        final books = crossBookScope(snapshot, run.bookId);
        if (books.isNotEmpty) summarySnapshotNotes(node);
        if (sourceBooksIdentity(books.values) !=
            sourceBooksIdentity(initialScope.values)) {
          return '历史分支的来源书设置不同，内容默认折叠';
        }
        for (final book in books.values) {
          final existing = await ai.store
              .customSelect(
                'SELECT b.id,COALESCE(m.trashed,0) trashed FROM books b LEFT JOIN book_library m ON m.book_id=b.id WHERE b.id=?',
                variables: [Variable(book.bookId)],
              )
              .getSingleOrNull();
          if (existing == null || existing.read<int>('trashed') != 0) {
            return '来源书已不存在或在回收站中，旧总结默认折叠';
          }
          if (jsonEncode((await ai.settings(book.bookId)).toJson()) !=
                  jsonEncode(book.settings.toJson()) ||
              (await ai.store.filterPolicy(book.bookId)).version !=
                  book.filterVersion) {
            return '来源书设置或过滤规则已变化，旧总结默认折叠';
          }
        }
        for (final note in snapshot['notes'] as List) {
          if (note is! Map) return '历史点子来源无法核验';
          final sourceBook = books[note['book']];
          if (books.isNotEmpty && sourceBook == null) return '历史点子不属于来源书';
          final warning = await _note(
            note,
            sourceBook?.bookId ?? run.bookId,
            sourceBook?.settings ?? settings,
            cancelled: cancelled,
            detached: books.isNotEmpty,
          );
          if (warning != null) return warning;
        }
        if (revision != scopeRevision()) return '阅读范围已变化，请重新检查来源';
        if (await requireReaderEditOrigin(repository, node)) {
          return null;
        }
        final parent = node.parentId;
        if (parent == null) return null;
        final previous = await repository.run(parent);
        if (previous == null) return '历史分支前文缺失，内容默认折叠';
        node = previous;
      }
    } catch (_) {
      return '历史记录或原文出处无法核验，内容默认折叠';
    }
  }

  Future<String?> _note(
    Map note,
    int book,
    CompanionSettings settings, {
    bool Function()? cancelled,
    bool detached = false,
  }) async {
    if (cancelled?.call() ?? false) return '检查已停止';
    if (note['body'] is! String ||
        (note['body'] as String).length > 8000 ||
        (note['excerpt'] != null && note['excerpt'] is! String) ||
        ((note['excerpt'] ?? '') as String).length > 8000) {
      return '历史点子内容无法核验，默认折叠';
    }
    if (note['book'] != null && note['book'] != book) {
      return '来源不属于当前书籍，内容默认折叠';
    }
    final attachments = IdeaAttachment.decode(
      note['attachments'],
      ownerBookId: book,
      hasLegacy: note['explanation'] != null,
      legacyUnits: ((note['excerpt'] ?? '') as String).length,
    );
    Future<void> check(SourceSelection source, CompanionSettings policy) async {
      if (source.bookId != book) throw StateError('出处不属于来源书');
      if (detached) {
        await checkIdeaSourceAcrossBooks(
          ai.store,
          source,
          policy,
          liveCheck: checkSource,
        );
      } else {
        await checkSource(source, policy);
      }
    }

    final access = IdeaAttachmentAccess(ai, checkSource: check);
    for (final item in attachments) {
      final warning = await access.warning(
        item,
        settings,
        cancelled: cancelled,
      );
      if (warning != null) return warning;
    }
    final id = note['explanation'];
    if (id == null) {
      return (note['excerpt'] ?? '') == '' ? null : '旧 AI 片段缺少出处，默认折叠';
    }
    if (id is! int || id <= 0) return '旧 AI 片段出处无效，默认折叠';
    final origin = await ai.byId(id);
    if (cancelled?.call() ?? false) return '检查已停止';
    if (origin == null || origin.source.bookId != book) {
      return '旧 AI 片段出处缺失，默认折叠';
    }
    await ai.validateFilteredHistory(origin);
    if (cancelled?.call() ?? false) return '检查已停止';
    if (!settings.strict) return null;
    if (!origin.settings.strict) return '此片段来自非严格模式解释，可能透露后文';
    final sources = [origin.source, ...await ai.provenanceFor(origin)];
    for (final source in sources) {
      if (cancelled?.call() ?? false) return '检查已停止';
      final current = await ai.store.selection(
        source.bookId,
        source.start,
        source.end,
      );
      if (cancelled?.call() ?? false) return '检查已停止';
      if (current.text != source.text) return '原文出处已变化，旧内容默认折叠';
      try {
        await check(source, settings);
      } on StateError {
        return '这段 AI 解读引用了当前允许范围外的原文，旧内容已折叠';
      }
      if (cancelled?.call() ?? false) return '检查已停止';
    }
    return null;
  }
}
