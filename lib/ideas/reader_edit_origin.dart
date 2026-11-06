import 'dart:convert';

import '../data/reader_store.dart';
import 'repository.dart';
import 'summary_context.dart';

/// A reader-edit origin ends AI ancestry only when it is backed by the exact
/// saved reader edit and a deliberately removed original summary.
bool readerEditOriginRequested(IdeaRun run) {
  if (run.snapshot.length > 256000) {
    throw StateError('整理稿讨论的快照过长');
  }
  final snapshot = jsonDecode(run.snapshot);
  if (snapshot is! Map) {
    throw StateError('整理稿讨论的快照无效');
  }
  final marker = snapshot['readerEditOnly'];
  if (snapshot.containsKey('readerEditOnly') && marker is! bool) {
    throw StateError('整理稿讨论的起点标记无效');
  }
  return marker == true;
}

void validateReaderEditOriginShape(IdeaRun run) {
  final snapshot = summarySnapshot(run);
  if (!readerEditOriginRequested(run) ||
      snapshot['context'] is! List ||
      (snapshot['context'] as List).isNotEmpty ||
      run.parentId == null ||
      summaryReaderEdit(run) == null) {
    throw StateError('整理稿讨论的独立起点无效');
  }
  summarySnapshotNotes(run);
}

void validateReaderEditOriginEvidence(
  IdeaRun run,
  IdeaRun? parent,
  SummaryEdit? edit, {
  required bool parentRemoved,
}) {
  validateReaderEditOriginShape(run);
  final frozen = summaryReaderEdit(run)!;
  if (parent == null ||
      parent.id != run.parentId ||
      parent.bookId != run.bookId ||
      parent.kind != 'summary' ||
      parent.ideaId != null ||
      !parentRemoved ||
      edit == null ||
      edit.id != frozen['id'] ||
      edit.runId != parent.id ||
      edit.body != frozen['body'] ||
      edit.created != frozen['created'] ||
      summaryNotesIdentity(summarySnapshotNotes(parent)) !=
          summaryNotesIdentity(summarySnapshotNotes(run))) {
    throw StateError('整理稿讨论的原稿或读者整理稿无法核验');
  }
}

Future<bool> requireReaderEditOrigin(
  IdeaRepository repository,
  IdeaRun run,
) async {
  if (!readerEditOriginRequested(run)) {
    return false;
  }
  validateReaderEditOriginShape(run);
  final latest = await repository.run(run.id);
  if (latest == null ||
      latest.bookId != run.bookId ||
      latest.kind != run.kind ||
      latest.ideaId != run.ideaId ||
      latest.parentId != run.parentId ||
      latest.snapshot != run.snapshot) {
    throw StateError('整理稿讨论的独立起点已变化');
  }
  final frozen = summaryReaderEdit(run)!;
  validateReaderEditOriginEvidence(
    run,
    await repository.run(run.parentId!),
    await repository.store.summaryEdit(frozen['id'] as int),
    parentRemoved: await repository.store.generatedRemoved(
      'idea_run',
      run.parentId!,
    ),
  );
  return true;
}
