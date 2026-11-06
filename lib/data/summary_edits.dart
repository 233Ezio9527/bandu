part of 'reader_store.dart';

const summaryEditMaxUnits = 64000;

class SummaryEdit {
  const SummaryEdit(this.id, this.runId, this.body, this.created);
  final int id, runId;
  final String body, created;
}

class SummaryEditPreview {
  const SummaryEditPreview(
    this.id,
    this.created,
    this.preview,
    this.characters,
  );
  final int id, characters;
  final String created, preview;
}

extension SummaryEditing on ReaderStore {
  Future<void> _createSummaryEdits() async {
    await customStatement(
      """CREATE TABLE idea_summary_edits (
      id INTEGER PRIMARY KEY,run_id INTEGER NOT NULL REFERENCES idea_runs(id) ON DELETE CASCADE,
      body TEXT NOT NULL CHECK(length(body)>0 AND length(body)<=64000),created TEXT NOT NULL)""",
    );
    await customStatement(
      'CREATE INDEX summary_edit_run_order ON idea_summary_edits(run_id,id)',
    );
  }

  SummaryEdit _summaryEdit(QueryRow row) => SummaryEdit(
    row.read<int>('id'),
    row.read<int>('run_id'),
    row.read<String>('body'),
    row.read<String>('created'),
  );
  Future<String?> summaryDraft(int runId) async => (await customSelect(
    'SELECT body FROM idea_drafts WHERE name=?',
    variables: [Variable('summary-edit:$runId')],
  ).getSingleOrNull())?.read<String>('body');

  Future<void> saveSummaryDraft(int runId, String body) =>
      transaction(() async {
        if (body.length > summaryEditMaxUnits) throw ArgumentError('草稿超出长度限制');
        final row = await customSelect(
          "SELECT content FROM idea_runs WHERE id=? AND kind='summary'",
          variables: [Variable(runId)],
        ).getSingleOrNull();
        if (row == null) throw StateError('原总结已不存在');
        final latest = await latestSummaryEdit(runId);
        if (body == (latest?.body ?? row.read<String>('content'))) {
          await customStatement('DELETE FROM idea_drafts WHERE name=?', [
            'summary-edit:$runId',
          ]);
        } else {
          await customStatement(
            'INSERT OR REPLACE INTO idea_drafts VALUES(?,?)',
            ['summary-edit:$runId', body],
          );
        }
      });

  Future<SummaryEdit?> latestSummaryEdit(int runId) async {
    final row = await customSelect(
      'SELECT * FROM idea_summary_edits WHERE run_id=? ORDER BY id DESC LIMIT 1',
      variables: [Variable(runId)],
    ).getSingleOrNull();
    return row == null ? null : _summaryEdit(row);
  }

  Future<SummaryEdit?> summaryEdit(int id) async {
    final row = await customSelect(
      'SELECT * FROM idea_summary_edits WHERE id=?',
      variables: [Variable(id)],
    ).getSingleOrNull();
    return row == null ? null : _summaryEdit(row);
  }

  Future<List<SummaryEditPreview>> summaryEdits(
    int runId, {
    int? before,
  }) async => [
    for (final row in await customSelect(
      'SELECT id,created,substr(body,1,200) preview,length(body) n FROM idea_summary_edits WHERE run_id=? ${before == null ? '' : 'AND id<?'} ORDER BY id DESC LIMIT 20',
      variables: [Variable(runId), if (before != null) Variable(before)],
    ).get())
      SummaryEditPreview(
        row.read<int>('id'),
        row.read<String>('created'),
        row.read<String>('preview'),
        row.read<int>('n'),
      ),
  ];
  Future<SummaryEdit> saveSummaryEdit(int runId, String body) =>
      transaction(() async {
        body = body.trim();
        if (body.isEmpty || body.length > summaryEditMaxUnits) {
          throw ArgumentError('整理稿需要 1–64000 个字符');
        }
        final origin = await customSelect(
          'SELECT kind,status FROM idea_runs WHERE id=?',
          variables: [Variable(runId)],
        ).getSingleOrNull();
        if (origin == null || origin.read<String>('kind') != 'summary') {
          throw StateError('只能整理已有的灵感总结');
        }
        if (origin.read<String>('status') == 'running') {
          throw StateError('请先完成或停止 AI 总结');
        }
        final latest = await latestSummaryEdit(runId);
        await customStatement('DELETE FROM idea_drafts WHERE name=?', [
          'summary-edit:$runId',
        ]);
        if (latest != null && latest.body == body) return latest;
        final id = await customInsert(
          'INSERT INTO idea_summary_edits(run_id,body,created) VALUES(?,?,?)',
          variables: [
            Variable(runId),
            Variable(body),
            Variable(DateTime.now().toUtc().toIso8601String()),
          ],
        );
        return (await summaryEdit(id))!;
      });
}
