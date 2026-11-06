import 'dart:convert';

import 'repository.dart';
import 'attachment.dart';
import 'cross_book_scope.dart';
import 'reply_identity.dart';

Map<String, dynamic> summarySnapshot(IdeaRun run) {
  if (run.kind != 'summary' ||
      run.ideaId != null ||
      run.snapshot.length > 256000) {
    throw StateError('总结来源无效，请选择完整的总结记录');
  }
  final value = jsonDecode(run.snapshot);
  if (value is! Map<String, dynamic>) throw StateError('总结快照格式无效');
  return value;
}

/// Follow-ups use the selected summary's original note snapshots, including
/// notes subsequently edited or moved to the recycle bin.
List<Idea> summarySnapshotNotes(IdeaRun run) {
  final snapshot = summarySnapshot(run),
      raw = snapshot['notes'],
      ids = snapshot['ids'];
  if (raw is! List ||
      ids is! List ||
      ids.isEmpty ||
      ids.length > 20 ||
      ids.any((id) => id is! int || id <= 0) ||
      ids.toSet().length != ids.length ||
      raw.length != ids.length) {
    throw StateError('总结的原始点子快照不完整');
  }
  final notes = <Idea>[];
  final scope = crossBookScope(snapshot, run.bookId);
  var units = 0;
  for (var i = 0; i < ids.length; i++) {
    final item = raw[i];
    if (item is! Map ||
        item['id'] != ids[i] ||
        (scope.isEmpty
            ? item['book'] != run.bookId
            : !scope.containsKey(item['book'])) ||
        item['body'] is! String ||
        (item['body'] as String).isEmpty ||
        (item['body'] as String).length > 8000 ||
        item['excerpt'] is! String ||
        (item['excerpt'] as String).length > 8000 ||
        (item['title'] != null && item['title'] is! String) ||
        ((item['title'] ?? '') as String).length > 120 ||
        item['tags'] is! List ||
        (item['tags'] as List).length > 12 ||
        (item['tags'] as List).any((t) => t is! String || t.length > 30) ||
        (item['explanation'] != null &&
            (item['explanation'] is! int ||
                (item['explanation'] as int) <= 0)) ||
        ((item['excerpt'] as String).isNotEmpty &&
            item['explanation'] == null)) {
      throw StateError('总结的原始点子来源无效');
    }
    final note = Idea(
      ids[i] as int,
      item['book'] as int,
      '',
      item['body'] as String,
      (item['tags'] as List).cast<String>(),
      '',
      item['explanation'] as int?,
      item['excerpt'] as String,
      title: (item['title'] ?? '') as String,
      attachments: IdeaAttachment.decode(
        item['attachments'],
        ownerBookId: item['book'] as int,
        hasLegacy: item['explanation'] != null,
        legacyUnits: (item['excerpt'] as String).length,
      ),
    );
    units +=
        note.title.length +
        note.body.length +
        note.excerpt.length +
        note.attachments.fold<int>(0, (sum, item) => sum + item.text.length);
    if (units > 24000) throw StateError('总结快照超过上下文上限');
    notes.add(note);
  }
  if (scope.isNotEmpty &&
      (notes.map((note) => note.bookId).toSet().length != scope.length ||
          !notes.any((note) => note.bookId == run.bookId))) {
    throw StateError('跨书总结的点子与来源书不匹配');
  }
  return notes;
}

String summaryNotesIdentity(List<Idea> notes) =>
    jsonEncode(notes.map((n) => n.snapshot()).toList());

Map<String, dynamic>? summaryReaderEdit(IdeaRun run) {
  final value = summarySnapshot(run)['summaryEdit'];
  if (value == null) return null;
  if (value is! Map<String, dynamic> ||
      value['id'] is! int ||
      (value['id'] as int) <= 0 ||
      value['run'] is! int ||
      value['run'] != run.parentId ||
      value['body'] is! String ||
      (value['body'] as String).isEmpty ||
      (value['body'] as String).length > 64000 ||
      value['created'] is! String ||
      (value['created'] as String).length > 100) {
    throw StateError('总结讨论中的整理稿快照无效');
  }
  return value;
}

String summaryQuestion(String question, Map<String, dynamic>? edit) =>
    edit == null
    ? question
    : jsonEncode({'追问': question, '读者整理稿（主观编辑，不是原文证据）': edit});

/// The existing per-book draft key remains portable; old plain-text drafts
/// still load, while new drafts retain their explicitly selected branch.
class SummaryReplyDraft {
  const SummaryReplyDraft(
    this.text, {
    this.parentId,
    this.editId,
    this.identity = const ReplyDraftIdentity(),
  });
  final String text;
  final int? parentId, editId;
  final ReplyDraftIdentity identity;
  SummaryReplyDraft withText(String value) => SummaryReplyDraft(
    value,
    parentId: parentId,
    editId: editId,
    identity: identity,
  );
  String encode() => jsonEncode({
    'format': 'bandu-summary-reply-v1',
    'text': text,
    'parent': parentId,
    'edit': editId,
    ...identity.toJson(),
  });
  factory SummaryReplyDraft.decode(String value) {
    dynamic decoded;
    try {
      decoded = jsonDecode(value);
    } on FormatException {
      return SummaryReplyDraft(value);
    }
    if (decoded is! Map || decoded['format'] != 'bandu-summary-reply-v1') {
      return SummaryReplyDraft(value);
    }
    final parent = decoded['parent'], edit = decoded['edit'];
    if (decoded['text'] is! String ||
        (decoded['text'] as String).length > 64000 ||
        (parent != null && (parent is! int || parent <= 0)) ||
        (edit != null && (edit is! int || edit <= 0 || parent == null))) {
      throw StateError('总结追问草稿格式无效');
    }
    return SummaryReplyDraft(
      decoded['text'] as String,
      parentId: parent as int?,
      editId: edit as int?,
      identity: ReplyDraftIdentity.decode(
        decoded,
        parentId: parent,
        editId: edit,
      ),
    );
  }
}
