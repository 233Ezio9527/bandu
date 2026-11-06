import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../ideas/attachment.dart';
import '../ideas/revision_context.dart';
import '../ideas/summary_context.dart';
import '../ideas/discussion_draft.dart';
import 'generated_cleanup.dart';
import 'reader_store.dart';

class GeneratedCleanupPreview {
  const GeneratedCleanupPreview._(
    this.selection,
    this.references,
    this.retainedUserBytes,
    this.signature,
    this._owner,
  );
  final List<GeneratedCleanupSnapshot> selection;
  final Map<String, int> references;
  final int retainedUserBytes;
  final String signature;
  final GeneratedCleanup _owner;
  int get payloadBytes =>
      selection.fold(0, (sum, row) => sum + row.entry.payloadBytes);

  Future<void> requireCurrent(GeneratedCleanup service) async {
    if (!identical(service, _owner)) throw StateError('清理预览不属于当前操作');
    await service.requireUnchanged(selection.first);
  }
}

/// Scans only reference metadata, four rows at a time. Raw generated bodies
/// are not selected. Unknown or oversized metadata cannot be silently skipped.
class CleanupReferenceScanner {
  CleanupReferenceScanner(this.cleanup);
  final GeneratedCleanup cleanup;
  ReaderStore get store => cleanup.store;
  static const metadataBytes = 1024000;
  static const batchSize = 4;

  static String _json(String column, String alias) =>
      "CASE WHEN typeof($column)='text' AND octet_length($column)<=$metadataBytes THEN $column ELSE NULL END $alias";

  Object? _decode(String text) {
    var depth = 0, quoted = false, escaped = false;
    for (final code in text.codeUnits) {
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (code == 92) {
          escaped = true;
        } else if (code == 34) {
          quoted = false;
        }
      } else if (code == 34) {
        quoted = true;
      } else if (code == 91 || code == 123) {
        if (++depth > 32) throw StateError('引用元数据嵌套过深，未进行清理');
      } else if (code == 93 || code == 125) {
        depth--;
      }
    }
    try {
      return jsonDecode(text);
    } on FormatException {
      throw StateError('引用元数据无法核验，未进行清理');
    }
  }

  String _text(QueryRow row, String column) {
    final result = row.readNullable<String>(column);
    if (result == null) throw StateError('引用元数据过大或类型无效，未进行清理');
    return result;
  }

  List<int> _ids(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List ||
        raw.length > 256 ||
        raw.any((id) => id is! int || id <= 0)) {
      throw StateError('引用身份列表无效，未进行清理');
    }
    return raw.cast<int>();
  }

  Future<GeneratedCleanupPreview> scan(
    List<GeneratedCleanupSnapshot> selection, {
    bool Function()? cancelled,
    void Function(String section, int records)? onProgress,
  }) async {
    if (selection.isEmpty ||
        selection.length > 200 ||
        selection.map((s) => s.entry.key).toSet().length != selection.length ||
        selection.map((s) => s.entry.bookId).toSet().length != 1 ||
        selection.any((s) => s.revision != selection.first.revision)) {
      throw ArgumentError('每次选择同一本书的 1–200 项不同成果，并重新核验预览');
    }
    for (final row in selection) {
      await cleanup.requireUnchanged(row);
    }
    void active() {
      if (cancelled?.call() ?? false) throw StateError('清理预览已取消');
    }

    active();
    final explanations = {
      for (final s in selection)
        if (s.entry.kind == 'explanation') s.entry.id,
    };
    final runs = {
      for (final s in selection)
        if (s.entry.kind == 'idea_run') s.entry.id,
    };
    final outputs = {
      for (final s in selection)
        if (s.entry.kind == 'analysis_output') s.entry.id,
    };
    final versions = {
      for (final s in selection)
        if (s.entry.kind == 'report_version') s.entry.id,
    };
    final counts = <String, int>{
      'aiHistory': 0,
      'ideas': 0,
      'ideaRevisions': 0,
      'ideaSnapshots': 0,
      'drafts': 0,
      'summaryEdits': 0,
      'analysisReuses': 0,
      'reportInputs': 0,
      'reportAncestors': 0,
    };
    var retained = 0, seen = 0;

    bool context(int? explanation, List<IdeaAttachment> attachments) =>
        explanations.contains(explanation) ||
        attachments.any(
          (a) => a.kind == 'ai' && explanations.contains(a.explanationId),
        );
    bool note(Map raw, int owner) {
      final legacy = raw['explanation'];
      if (legacy != null && (legacy is! int || legacy <= 0)) {
        throw StateError('点子引用身份无效');
      }
      return context(
        legacy as int?,
        IdeaAttachment.decode(
          raw['attachments'],
          ownerBookId: owner,
          hasLegacy: legacy != null,
        ),
      );
    }

    Future<void> each(
      String section,
      String from,
      String id,
      String fields,
      void Function(QueryRow) visit,
    ) async {
      int? cursor;
      while (true) {
        active();
        await cleanup.requireUnchanged(selection.first);
        final rows = await store
            .customSelect(
              '''SELECT $id cursor,$fields FROM $from
          ${cursor == null ? '' : 'WHERE $id>?'} ORDER BY $id LIMIT $batchSize''',
              variables: [if (cursor != null) Variable(cursor)],
            )
            .get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          active();
          visit(row);
          seen++;
          onProgress?.call(section, seen);
        }
        await cleanup.requireUnchanged(selection.first);
        cursor = rows.last.read<int>('cursor');
      }
    }

    Future<GeneratedCleanupPreview> read() async {
      await cleanup.requireUnchanged(selection.first);
      await each(
        'aiHistory',
        'ai_explanations g',
        'g.id',
        'g.parent_id,g.reply_to,g.topic_id,${_json('g.context', 'context')}',
        (row) {
          final raw = _decode(_text(row, 'context'));
          if (raw is! Map) throw StateError('AI 历史引用格式无效');
          if (explanations.contains(row.read<int>('cursor'))) return;
          var affected =
              [
                row.readNullable<int>('parent_id'),
                row.readNullable<int>('reply_to'),
                row.readNullable<int>('topic_id'),
              ].any(explanations.contains) ||
              _ids(raw['ids']).any(explanations.contains);
          final materials = raw['materials'];
          if (materials != null) {
            if (materials is! List ||
                materials.length > 2 ||
                materials.any(
                  (m) => m is! Map || m['id'] is! int || m['id'] <= 0,
                )) {
              throw StateError('解析资料引用格式无效');
            }
            affected |= materials.any(
              (m) => outputs.contains((m as Map)['id']),
            );
          }
          if (affected) counts['aiHistory'] = counts['aiHistory']! + 1;
        },
      );
      await each(
        'ideas',
        'ideas i',
        'i.id',
        'i.book_id,i.explanation_id,${_json('i.attachments', 'attachments')},COALESCE(octet_length(i.body),0)+COALESCE(octet_length(i.title),0)+COALESCE(octet_length(i.tags),0)+COALESCE(octet_length(i.excerpt),0)+COALESCE(octet_length(i.attachments),0) kept',
        (row) {
          final affected = context(
            row.readNullable<int>('explanation_id'),
            IdeaAttachment.decode(
              _text(row, 'attachments'),
              ownerBookId: row.read<int>('book_id'),
              hasLegacy: row.readNullable<int>('explanation_id') != null,
            ),
          );
          if (affected) {
            counts['ideas'] = counts['ideas']! + 1;
            retained += row.read<int>('kept');
          }
        },
      );
      await each(
        'ideaRevisions',
        'idea_revisions v JOIN ideas i ON i.id=v.idea_id',
        'v.id',
        'i.book_id,${_json('v.context', 'context')},octet_length(v.body)+octet_length(v.title)+octet_length(v.tags)+octet_length(v.context) kept',
        (row) {
          final value = IdeaRevisionContext.decode(
            _text(row, 'context'),
            bookId: row.read<int>('book_id'),
          );
          if (value != null &&
              context(value.legacy.explanationId, value.attachments)) {
            counts['ideaRevisions'] = counts['ideaRevisions']! + 1;
            retained += row.read<int>('kept');
          }
        },
      );
      await each(
        'ideaSnapshots',
        'idea_runs r',
        'r.id',
        'r.book_id,r.parent_id,${_json('r.snapshot', 'snapshot')}',
        (row) {
          final raw = _decode(_text(row, 'snapshot'));
          if (raw is! Map) throw StateError('点子讨论快照格式无效');
          if (runs.contains(row.read<int>('cursor'))) return;
          var affected =
              runs.contains(row.readNullable<int>('parent_id')) ||
              _ids(raw['context']).any(runs.contains);
          final edit = raw['summaryEdit'];
          if (edit != null) {
            if (edit is! Map || edit['run'] is! int || edit['run'] <= 0) {
              throw StateError('整理稿引用格式无效');
            }
            affected |= runs.contains(edit['run']);
          }
          final notes = raw['notes'];
          if (notes != null) {
            if (notes is! List || notes.length > 20) {
              throw StateError('点子讨论来源数量无效');
            }
            for (final item in notes) {
              if (item is! Map) throw StateError('点子讨论来源格式无效');
              final owner = item['book'] ?? row.read<int>('book_id');
              if (owner is! int || owner <= 0) throw StateError('点子讨论所属书无效');
              affected |= note(item, owner);
            }
          }
          if (affected) counts['ideaSnapshots'] = counts['ideaSnapshots']! + 1;
        },
      );
      await each(
        'drafts',
        '''idea_drafts d LEFT JOIN ideas i ON
        (d.name LIKE 'reply:%' AND i.id=CAST(substr(d.name,7) AS INTEGER))
        OR (d.name LIKE 'edit:%' AND i.id=CAST(substr(d.name,6) AS INTEGER))''',
        'd.rowid',
        'd.name,${_json('d.body', 'body')},octet_length(d.body) kept,i.book_id,i.explanation_id,${_json('i.attachments', 'attachments')}',
        (row) {
          final name = row.read<String>('name'), body = _text(row, 'body');
          var affected = false;
          final fresh = RegExp(r'^new:([1-9][0-9]*):([0-9]+)$')
              .firstMatch(name);
          if (fresh != null) {
            affected = explanations.contains(int.tryParse(fresh[2]!));
            final trimmed = body.trimLeft();
            if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
              final raw = _decode(body);
              if (raw is Map && raw.containsKey('context')) {
                final value = IdeaRevisionContext.decode(
                  raw['context'],
                  bookId: int.parse(fresh[1]!),
                );
                if (value != null) {
                  affected |= context(
                    value.legacy.explanationId,
                    value.attachments,
                  );
                }
              }
            }
          } else if (name.startsWith('edit:')) {
            final owner = row.readNullable<int>('book_id');
            if (!RegExp(r'^edit:[1-9][0-9]*$').hasMatch(name) ||
                owner == null) {
              throw StateError('点子编辑草稿缺少有效所属记录，未清理');
            }
            if (body.isNotEmpty) {
              final raw = _decode(body);
              if (raw is! Map || raw['format'] != 'bandu-idea-edit-v1') {
                throw StateError('点子编辑草稿格式无效，未清理');
              }
              final value = IdeaRevisionContext.decode(
                raw['context'],
                bookId: owner,
              );
              if (value == null) throw StateError('点子编辑草稿缺少上下文，未清理');
              affected = context(value.legacy.explanationId, value.attachments);
            }
          } else if (RegExp(r'^reply:[1-9][0-9]*$').hasMatch(name)) {
            affected = runs.contains(
              DiscussionReplyDraft.decode(body).parentId,
            );
            final owner = row.readNullable<int>('book_id');
            if (owner != null) {
              affected =
                  affected ||
                  context(
                    row.readNullable<int>('explanation_id'),
                    IdeaAttachment.decode(
                      _text(row, 'attachments'),
                      ownerBookId: owner,
                      hasLegacy:
                          row.readNullable<int>('explanation_id') != null,
                    ),
                  );
            }
          } else if (RegExp(r'^summary:[1-9][0-9]*$').hasMatch(name)) {
            final trimmed = body.trimLeft();
            if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
              _decode(body);
            }
            affected = runs.contains(SummaryReplyDraft.decode(body).parentId);
          } else {
            final edit = RegExp(r'^summary-edit:([1-9][0-9]*)$')
                .firstMatch(name);
            if (edit != null) affected = runs.contains(int.tryParse(edit[1]!));
          }
          if (affected) {
            counts['drafts'] = counts['drafts']! + 1;
            retained += row.read<int>('kept');
          }
        },
      );
      await each(
        'summaryEdits',
        'idea_summary_edits e',
        'e.id',
        'e.run_id,octet_length(e.body) kept',
        (row) {
          if (runs.contains(row.read<int>('run_id'))) {
            counts['summaryEdits'] = counts['summaryEdits']! + 1;
            retained += row.read<int>('kept');
          }
        },
      );
      await each(
        'analysisReuses',
        'analysis_outputs o',
        'o.id',
        'o.reused_from',
        (row) {
          if (!outputs.contains(row.read<int>('cursor')) &&
              outputs.contains(row.readNullable<int>('reused_from'))) {
            counts['analysisReuses'] = counts['analysisReuses']! + 1;
          }
        },
      );
      if (outputs.isNotEmpty) {
        counts['reportInputs'] =
            (await store
                    .customSelect(
                      'SELECT COUNT(DISTINCT node_id) n FROM report_inputs WHERE output_id IN (${List.filled(outputs.length, '?').join(',')})',
                      variables: outputs.map(Variable.new).toList(),
                    )
                    .getSingle())
                .read<int>('n');
      }
      if (versions.isNotEmpty) {
        counts['reportAncestors'] = (await store.customSelect(
          '''WITH RECURSIVE affected(id) AS (
          SELECT parent_id FROM report_edges WHERE child_id IN (SELECT node_id FROM report_versions WHERE id IN (${List.filled(versions.length, '?').join(',')}))
          UNION SELECT e.parent_id FROM report_edges e JOIN affected a ON e.child_id=a.id)
          SELECT COUNT(*) n FROM affected''',
          variables: versions.map(Variable.new).toList(),
        ).getSingle()).read<int>('n');
      }
      active();
      await cleanup.requireUnchanged(selection.first);
      final stamps = selection.map((s) => s.signature).toList()..sort();
      final signature = sha256
          .convert(
            utf8.encode(
              jsonEncode({
                'targets': stamps,
                'references': counts,
                'retainedUserBytes': retained,
              }),
            ),
          )
          .toString();
      return GeneratedCleanupPreview._(
        List.unmodifiable(selection),
        Map.unmodifiable(counts),
        retained,
        signature,
        cleanup,
      );
    }

    final result = await read();
    active();
    await result.requireCurrent(cleanup);
    return result;
  }
}
