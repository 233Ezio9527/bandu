part of 'reader_store.dart';

class StoredReport {
  StoredReport(QueryRow row)
    : id = row.read<int>('id'),
      bookId = row.read<int>('book_id'),
      revision = row.read<int>('revision'),
      prepared = row.read<int>('prepared') != 0,
      tokenLimit = row.read<int>('token_limit'),
      afterUsage = row.read<int>('after_usage'),
      status = row.read<String>('status'),
      focus = row.read<String>('focus'),
      dependency = row.read<String>('dependency'),
      error = row.read<String>('error'),
      settings =
          jsonDecode(row.read<String>('settings_json')) as Map<String, dynamic>,
      created = row.read<String>('created');
  final int id, bookId, revision, tokenLimit, afterUsage;
  final bool prepared;
  final String status, focus, dependency, error, created;
  final Map<String, dynamic> settings;
}

class ReportNode {
  ReportNode(QueryRow row)
    : id = row.read<int>('id'),
      reportId = row.read<int>('report_id'),
      level = row.read<int>('level'),
      ordinal = row.read<int>('ordinal'),
      status = row.read<String>('status');
  final int id, reportId, level, ordinal;
  final String status;
}

class ReportVersion {
  ReportVersion(QueryRow row)
    : id = row.read<int>('id'),
      nodeId = row.read<int>('node_id'),
      status = row.read<String>('status'),
      content = row.read<String>('content'),
      parsed =
          jsonDecode(row.read<String>('parsed_json')) as Map<String, dynamic>,
      error = row.read<String>('error'),
      usage = row.readNullable<int>('usage');
  final int id, nodeId;
  final int? usage;
  final String status, content, error;
  final Map<String, dynamic> parsed;
}

extension ReportData on ReaderStore {
  Future<void> _createReportTables() async {
    await customStatement(
      '''CREATE TABLE reports (
      id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL REFERENCES books(id),
      revision INTEGER NOT NULL,dependency TEXT NOT NULL,settings_json TEXT NOT NULL,
      focus TEXT NOT NULL,token_limit INTEGER NOT NULL DEFAULT 0 CHECK(token_limit>=0),
      after_usage INTEGER NOT NULL DEFAULT 0,prepared INTEGER NOT NULL DEFAULT 0 CHECK(prepared IN (0,1)),
      status TEXT NOT NULL CHECK(status IN ('preparing','paused','running','complete','stale','failed')),
      error TEXT NOT NULL DEFAULT '',created TEXT NOT NULL,updated TEXT NOT NULL)''',
    );
    await customStatement('CREATE INDEX reports_book ON reports(book_id,id)');
    await customStatement('''CREATE TABLE report_nodes (
      id INTEGER PRIMARY KEY,report_id INTEGER NOT NULL REFERENCES reports(id) ON DELETE CASCADE,
      level INTEGER NOT NULL CHECK(level>=0),ordinal INTEGER NOT NULL CHECK(ordinal>=0),
      status TEXT NOT NULL CHECK(status IN ('pending','running','complete','failed')),
      UNIQUE(report_id,level,ordinal))''');
    await customStatement('''CREATE TABLE report_inputs (
      node_id INTEGER NOT NULL REFERENCES report_nodes(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL CHECK(ordinal>=0 AND ordinal<4),
      output_id INTEGER NOT NULL REFERENCES analysis_outputs(id),
      PRIMARY KEY(node_id,ordinal)) WITHOUT ROWID''');
    await customStatement('''CREATE TABLE report_edges (
      parent_id INTEGER NOT NULL REFERENCES report_nodes(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL CHECK(ordinal>=0 AND ordinal<4),
      child_id INTEGER NOT NULL REFERENCES report_nodes(id) ON DELETE CASCADE,
      PRIMARY KEY(parent_id,ordinal),UNIQUE(child_id)) WITHOUT ROWID''');
    await customStatement('''CREATE TABLE report_versions (
      id INTEGER PRIMARY KEY,node_id INTEGER NOT NULL REFERENCES report_nodes(id) ON DELETE CASCADE,
      status TEXT NOT NULL CHECK(status IN ('running','complete','failed','paused')),
      content TEXT NOT NULL DEFAULT '' CHECK(length(content)<=12000),
      parsed_json TEXT NOT NULL DEFAULT '{}' CHECK(length(parsed_json)<=16000),
      profile_json TEXT NOT NULL,error TEXT NOT NULL DEFAULT '',usage INTEGER CHECK(usage>=0),
      created TEXT NOT NULL,updated TEXT NOT NULL)''');
    await customStatement(
      'CREATE INDEX report_version_node ON report_versions(node_id,id)',
    );
  }

  Future<StoredReport?> report(int id) async {
    final row = await customSelect(
      'SELECT * FROM reports WHERE id=?',
      variables: [Variable(id)],
    ).getSingleOrNull();
    return row == null ? null : StoredReport(row);
  }

  Future<List<StoredReport>> reports(int bookId, {int? before}) async => [
    for (final row in await customSelect(
      '''SELECT * FROM reports WHERE book_id=?
      ${before == null ? '' : 'AND id<?'} ORDER BY id DESC LIMIT 20''',
      variables: [Variable(bookId), if (before != null) Variable(before)],
    ).get())
      StoredReport(row),
  ];
  Future<void> setReportStatus(
    int id,
    String status, {
    String error = '',
  }) async {
    if (![
          'preparing',
          'paused',
          'running',
          'complete',
          'stale',
          'failed',
        ].contains(status) ||
        error.length > 2000) {
      throw ArgumentError('报告状态无效');
    }
    await customStatement(
      'UPDATE reports SET status=?,error=?,updated=? WHERE id=?',
      [status, error, DateTime.now().toUtc().toIso8601String(), id],
    );
  }

  Future<int> appendReportNode(
    int reportId,
    int level,
    int ordinal, {
    List<int> outputs = const [],
    List<int> children = const [],
  }) => transaction(() async {
    final owner = await report(reportId);
    if (owner == null || owner.prepared || owner.status != 'preparing') {
      throw StateError('报告已结束准备，不能变更资料');
    }
    if (level < 0 ||
        ordinal < 0 ||
        (level == 0
            ? (outputs.isEmpty || outputs.length > 4 || children.isNotEmpty)
            : (children.isEmpty || children.length > 4 || outputs.isNotEmpty))) {
      throw ArgumentError('报告分层输入无效');
    }
    final id = await customInsert(
      "INSERT INTO report_nodes(report_id,level,ordinal,status) VALUES(?,?,?,'pending')",
      variables: [Variable(reportId), Variable(level), Variable(ordinal)],
    );
    for (var i = 0; i < outputs.length; i++) {
      final row = await customSelect(
        '''SELECT j.book_id,j.revision,o.status
        FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id
        JOIN analysis_jobs j ON j.id=s.job_id WHERE o.id=?''',
        variables: [Variable(outputs[i])],
      ).getSingleOrNull();
      if (row?.read<int>('book_id') != owner.bookId ||
          row?.read<int>('revision') != owner.revision ||
          row?.read<String>('status') != 'complete') {
        throw StateError('报告解析资料与本书或版本不一致');
      }
      await customStatement('INSERT INTO report_inputs VALUES(?,?,?)', [
        id,
        i,
        outputs[i],
      ]);
    }
    for (var i = 0; i < children.length; i++) {
      final child = await customSelect(
        'SELECT report_id,level FROM report_nodes WHERE id=?',
        variables: [Variable(children[i])],
      ).getSingleOrNull();
      if (child?.read<int>('report_id') != reportId ||
          child?.read<int>('level') != level - 1) {
        throw StateError('报告层级来源不匹配');
      }
      await customStatement('INSERT INTO report_edges VALUES(?,?,?)', [
        id,
        i,
        children[i],
      ]);
    }
    return id;
  });
  Future<ReportNode?> nextReportNode(int reportId) async {
    final row = await customSelect(
      "SELECT * FROM report_nodes WHERE report_id=? AND status!='complete' ORDER BY level,ordinal LIMIT 1",
      variables: [Variable(reportId)],
    ).getSingleOrNull();
    return row == null ? null : ReportNode(row);
  }

  Future<ReportVersion?> reportVersion(
    int nodeId, {
    bool complete = false,
  }) async {
    final row = await customSelect(
      '''SELECT * FROM report_versions WHERE node_id=?
      ${complete ? "AND status='complete'" : ''} ORDER BY id DESC LIMIT 1''',
      variables: [Variable(nodeId)],
    ).getSingleOrNull();
    return row == null ? null : ReportVersion(row);
  }

  Future<({int nodes, int complete, int materials})> reportProgress(
    int id,
  ) async {
    final row = await customSelect(
      '''SELECT COUNT(*) n,COALESCE(SUM(status='complete'),0) c FROM report_nodes WHERE report_id=?''',
      variables: [Variable(id)],
    ).getSingle();
    final count = await customSelect(
      '''SELECT COUNT(*) n FROM report_inputs i JOIN report_nodes n ON n.id=i.node_id WHERE n.report_id=?''',
      variables: [Variable(id)],
    ).getSingle();
    return (
      nodes: row.read<int>('n'),
      complete: row.read<int>('c'),
      materials: count.read<int>('n'),
    );
  }

  Future<void> recoverReports() async {
    final now = DateTime.now().toUtc().toIso8601String();
    await customStatement(
      "UPDATE reports SET status='paused',error='上次报告已暂停，请手动继续',updated=? WHERE status IN ('running','preparing')",
      [now],
    );
    await customStatement(
      "UPDATE report_versions SET status='paused',error='上次请求已中断，旧输出保留',updated=? WHERE status='running'",
      [now],
    );
    await customStatement(
      "UPDATE report_nodes SET status='failed' WHERE status='running'",
    );
  }
}
