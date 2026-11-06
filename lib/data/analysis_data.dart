part of 'reader_store.dart';

class StoredAnalysisJob {
  StoredAnalysisJob(QueryRow row)
    : id = row.read<int>('id'),
      bookId = row.read<int>('book_id'),
      mode = row.read<String>('mode'),
      status = row.read<String>('status'),
      units = row.read<int>('units'),
      revision = row.read<int>('revision'),
      tokenLimit = row.read<int>('token_limit'),
      prepared = row.read<int>('prepared') != 0,
      totalSegments = row.read<int>('total_segments'),
      focus = row.read<String>('focus'),
      source =
          jsonDecode(row.read<String>('source_json')) as Map<String, dynamic>,
      estimate =
          jsonDecode(row.read<String>('estimate_json')) as Map<String, dynamic>,
      error = row.read<String>('error'),
      created = row.read<String>('created'),
      updated = row.read<String>('updated');
  final int id, bookId, units, revision, tokenLimit, totalSegments;
  final bool prepared;
  final String mode, status, focus, error, created, updated;
  final Map<String, dynamic> source, estimate;
}

class AnalysisSegmentDraft {
  const AnalysisSegmentDraft(
    this.ordinal,
    this.start,
    this.end,
    this.hash, {
    this.chapterOrdinal,
    this.empty = false,
  });
  final int ordinal, start, end;
  final String hash;
  final int? chapterOrdinal;
  final bool empty;
}

class StoredAnalysisSegment {
  StoredAnalysisSegment(QueryRow row)
    : id = row.read<int>('id'),
      jobId = row.read<int>('job_id'),
      ordinal = row.read<int>('ordinal'),
      start = row.read<int>('start'),
      end = row.read<int>('end'),
      hash = row.read<String>('source_hash'),
      chapterOrdinal = row.readNullable<int>('chapter_ordinal'),
      status = row.read<String>('status');
  final int id, jobId, ordinal, start, end;
  final int? chapterOrdinal;
  final String hash, status;
}

class StoredAnalysisOutput {
  StoredAnalysisOutput(QueryRow row)
    : id = row.read<int>('id'),
      segmentId = row.read<int>('segment_id'),
      inputHash = row.read<String>('input_hash'),
      source =
          jsonDecode(row.read<String>('source_json')) as Map<String, dynamic>,
      profile =
          jsonDecode(row.read<String>('profile_json')) as Map<String, dynamic>,
      settings =
          jsonDecode(row.read<String>('settings_json')) as Map<String, dynamic>,
      content = row.read<String>('content'),
      summary = row.read<String>('summary'),
      status = row.read<String>('status'),
      error = row.read<String>('error'),
      usage = row.readNullable<int>('usage'),
      reusedFrom = row.readNullable<int>('reused_from'),
      created = row.read<String>('created');
  final int id, segmentId;
  final int? usage, reusedFrom;
  final String inputHash, content, summary, status, error, created;
  final Map<String, dynamic> source, profile, settings;
}

extension AnalysisStore on ReaderStore {
  Future<void> setAnalysisJobLimit(int id, int limit) async {
    if (limit < 0 || limit > 1000000000000) throw ArgumentError('解析上限无效');
    final job = await analysisJob(id);
    if (job == null || !['paused', 'waiting', 'failed'].contains(job.status)) {
      throw StateError('请先暂停解析再修改上限');
    }
    await customStatement(
      'UPDATE analysis_jobs SET token_limit=?,updated=? WHERE id=?',
      [limit, DateTime.now().toUtc().toIso8601String(), id],
    );
  }

  Future<void> retryAnalysisSegments(int jobId) => customStatement(
    "UPDATE analysis_segments SET status='pending' WHERE job_id=? AND status='failed'",
    [jobId],
  );

  Future<void> seedAnalysisRead(int jobId) async {
    final job = await analysisJob(jobId);
    if (job == null) return;
    var after = -1;
    while (true) {
      final rows = await customSelect(
        'SELECT start,end FROM read_ranges WHERE book_id=? AND start>? ORDER BY start LIMIT 100',
        variables: [Variable(job.bookId), Variable(after)],
      ).get();
      if (rows.isEmpty) break;
      await markAnalysisRead(jobId, [
        for (final row in rows)
          SourceRange(row.read<int>('start'), row.read<int>('end')),
      ]);
      after = rows.last.read<int>('start');
    }
  }

  Future<void> _createAnalysisTables() async {
    await customStatement('''CREATE TABLE analysis_settings (
      book_id INTEGER PRIMARY KEY REFERENCES books(id) ON DELETE CASCADE,
      mode TEXT NOT NULL DEFAULT 'asRead' CHECK(mode IN ('none','asRead','full')),
      revision INTEGER NOT NULL DEFAULT 0,focus TEXT NOT NULL DEFAULT '')''');
    await customStatement('''CREATE TABLE analysis_jobs (
      id INTEGER PRIMARY KEY,book_id INTEGER NOT NULL REFERENCES books(id),
      mode TEXT NOT NULL CHECK(mode IN ('asRead','full')),
      status TEXT NOT NULL CHECK(status IN ('preparing','paused','waiting','running','complete','failed','stale')),
      units INTEGER NOT NULL CHECK(units>0),revision INTEGER NOT NULL,
      token_limit INTEGER NOT NULL DEFAULT 0 CHECK(token_limit>=0),
      prepared INTEGER NOT NULL DEFAULT 0 CHECK(prepared IN (0,1)),
      total_segments INTEGER NOT NULL CHECK(total_segments>0),focus TEXT NOT NULL,
      source_json TEXT NOT NULL,estimate_json TEXT NOT NULL,error TEXT NOT NULL DEFAULT '',
      created TEXT NOT NULL,updated TEXT NOT NULL)''');
    await customStatement(
      'CREATE INDEX analysis_book_jobs ON analysis_jobs(book_id,id)',
    );
    await customStatement('''CREATE TABLE analysis_segments (
      id INTEGER PRIMARY KEY,job_id INTEGER NOT NULL REFERENCES analysis_jobs(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL,start INTEGER NOT NULL,end INTEGER NOT NULL CHECK(end>start),
      source_hash TEXT NOT NULL CHECK(length(source_hash)=64),chapter_ordinal INTEGER,
      status TEXT NOT NULL CHECK(status IN ('pending','eligible','running','complete','skipped','failed')),
      UNIQUE(job_id,ordinal),UNIQUE(job_id,start))''');
    await customStatement(
      'CREATE INDEX analysis_pending ON analysis_segments(job_id,status,ordinal)',
    );
    await customStatement(
      'CREATE INDEX analysis_source ON analysis_segments(job_id,start)',
    );
    await customStatement('''CREATE TABLE analysis_outputs (
      id INTEGER PRIMARY KEY,segment_id INTEGER NOT NULL REFERENCES analysis_segments(id) ON DELETE CASCADE,
      input_hash TEXT NOT NULL CHECK(length(input_hash)=64),source_json TEXT NOT NULL,
      profile_json TEXT NOT NULL,settings_json TEXT NOT NULL,content TEXT NOT NULL DEFAULT '',
      summary TEXT NOT NULL DEFAULT '',status TEXT NOT NULL CHECK(status IN ('running','complete','failed','stopped','paused')),
      error TEXT NOT NULL DEFAULT '',usage INTEGER CHECK(usage>=0),
      reused_from INTEGER REFERENCES analysis_outputs(id) ON DELETE SET NULL,
      created TEXT NOT NULL,updated TEXT NOT NULL)''');
    await customStatement(
      'CREATE INDEX analysis_output_input ON analysis_outputs(input_hash,id)',
    );
    await customStatement('''CREATE TABLE analysis_facts (
      output_id INTEGER NOT NULL REFERENCES analysis_outputs(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL,kind TEXT NOT NULL,name TEXT NOT NULL,body TEXT NOT NULL,
      quote TEXT NOT NULL,inferred INTEGER NOT NULL CHECK(inferred IN (0,1)),
      PRIMARY KEY(output_id,ordinal)) WITHOUT ROWID''');
  }

  Future<({String mode, int revision, String focus})> analysisOptions(
    int bookId,
  ) async {
    final row = await customSelect(
      'SELECT * FROM analysis_settings WHERE book_id=?',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    return (
      mode: row?.read<String>('mode') ?? 'asRead',
      revision: row?.read<int>('revision') ?? 0,
      focus: row?.read<String>('focus') ?? '',
    );
  }

  Future<void> saveAnalysisOptions(
    int bookId,
    String mode,
    String focus,
  ) async {
    if (!['none', 'asRead', 'full'].contains(mode) || focus.length > 4000) {
      throw ArgumentError('解析偏好无效');
    }
    await transaction(() async {
      await customStatement(
        '''INSERT INTO analysis_settings(book_id,mode,focus) VALUES(?,?,?)
        ON CONFLICT(book_id) DO UPDATE SET mode=excluded.mode,focus=excluded.focus''',
        [bookId, mode, focus],
      );
      if (mode == 'none') {
        await customStatement(
          "UPDATE analysis_jobs SET status='paused',updated=? WHERE book_id=? AND status IN ('waiting','running')",
          [DateTime.now().toUtc().toIso8601String(), bookId],
        );
      }
    });
  }

  Future<void> invalidateAnalysis(int bookId) async {
    await customStatement(
      "UPDATE reports SET status='stale',error='原文、目录或过滤设置已变化，请重新准备报告',updated=? WHERE book_id=?",
      [DateTime.now().toUtc().toIso8601String(), bookId],
    );
    await customStatement(
      'INSERT OR IGNORE INTO analysis_settings(book_id) VALUES(?)',
      [bookId],
    );
    await customStatement(
      'UPDATE analysis_settings SET revision=revision+1 WHERE book_id=?',
      [bookId],
    );
    await customStatement(
      "UPDATE analysis_jobs SET status='stale',error='原文、目录或过滤设置已变化，请手动补充解析',updated=? WHERE book_id=? AND status<>'stale'",
      [DateTime.now().toUtc().toIso8601String(), bookId],
    );
  }

  Future<int> createAnalysisJob({
    required int bookId,
    required String mode,
    required int units,
    required int revision,
    required int tokenLimit,
    required int totalSegments,
    required String focus,
    required Map<String, dynamic> source,
    required Map<String, dynamic> estimate,
  }) async {
    if (!['asRead', 'full'].contains(mode) ||
        units <= 0 ||
        revision < 0 ||
        tokenLimit < 0 ||
        tokenLimit > 1000000000000 ||
        totalSegments < 1 ||
        focus.length > 12100) {
      throw ArgumentError('解析任务参数无效');
    }
    final now = DateTime.now().toUtc().toIso8601String();
    return transaction(() async {
      final book = await customSelect(
        'SELECT units FROM books WHERE id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull();
      if (book?.read<int>('units') != units ||
          (await analysisOptions(bookId)).revision != revision) {
        throw StateError('解析准备已过期');
      }
      return customInsert(
        '''INSERT INTO analysis_jobs(book_id,mode,status,units,revision,token_limit,total_segments,focus,source_json,estimate_json,created,updated)
        VALUES(?,?,'preparing',?,?,?,?,?,?,?,?,?)''',
        variables: [
          Variable(bookId),
          Variable(mode),
          Variable(units),
          Variable(revision),
          Variable(tokenLimit),
          Variable(totalSegments),
          Variable(focus),
          Variable(jsonEncode(source)),
          Variable(jsonEncode(estimate)),
          Variable(now),
          Variable(now),
        ],
      );
    });
  }

  Future<StoredAnalysisJob?> analysisJob(int id) async {
    final row = await customSelect(
      'SELECT * FROM analysis_jobs WHERE id=?',
      variables: [Variable(id)],
    ).getSingleOrNull();
    return row == null ? null : StoredAnalysisJob(row);
  }

  Future<List<StoredAnalysisJob>> analysisJobs(
    int bookId, {
    int? before,
  }) async => [
    for (final row in await customSelect(
      '''SELECT * FROM analysis_jobs WHERE book_id=?
      ${before == null ? '' : 'AND id<?'} ORDER BY id DESC LIMIT 20''',
      variables: [Variable(bookId), if (before != null) Variable(before)],
    ).get())
      StoredAnalysisJob(row),
  ];

  Future<void> appendAnalysisSegments(
    int jobId,
    List<AnalysisSegmentDraft> values,
  ) async {
    if (values.isEmpty || values.length > 64) {
      throw ArgumentError('每批解析分段为1–64条');
    }
    await transaction(() async {
      final job = await analysisJob(jobId);
      if (job == null || job.prepared || job.status != 'preparing') {
        throw StateError('解析准备状态已变化');
      }
      final previous = await customSelect(
        'SELECT ordinal,end FROM analysis_segments WHERE job_id=? ORDER BY ordinal DESC LIMIT 1',
        variables: [Variable(jobId)],
      ).getSingleOrNull();
      var ordinal = (previous?.read<int>('ordinal') ?? -1) + 1,
          start = previous?.read<int>('end') ?? 0;
      for (final value in values) {
        if (value.ordinal != ordinal ||
            value.start != start ||
            value.end <= start ||
            value.end > job.units ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(value.hash)) {
          throw ArgumentError('解析分段不连续');
        }
        ordinal++;
        start = value.end;
      }
      if (ordinal > job.totalSegments) throw StateError('解析分段超出预计数量');
      await batch((batch) {
        for (final value in values) {
          batch.customStatement(
            '''INSERT INTO analysis_segments
          (job_id,ordinal,start,end,source_hash,chapter_ordinal,status) VALUES(?,?,?,?,?,?,?)''',
            [
              jobId,
              value.ordinal,
              value.start,
              value.end,
              value.hash,
              value.chapterOrdinal,
              value.empty ? 'skipped' : 'pending',
            ],
          );
        }
      });
    });
  }

  Future<void> finishAnalysisPreparation(int jobId) => transaction(() async {
    final job = await analysisJob(jobId);
    if (job == null || job.status != 'preparing') {
      throw StateError('解析任务已暂停或变化');
    }
    final row = await customSelect(
      'SELECT COUNT(*) n,MAX(end) last FROM analysis_segments WHERE job_id=?',
      variables: [Variable(jobId)],
    ).getSingle();
    if (row.read<int>('n') != job.totalSegments ||
        row.readNullable<int>('last') != job.units) {
      throw StateError('解析分段准备未完成');
    }
    await customStatement(
      "UPDATE analysis_jobs SET prepared=1,status='paused',updated=? WHERE id=?",
      [DateTime.now().toUtc().toIso8601String(), jobId],
    );
  });

  Future<void> updateAnalysisJob(
    int id,
    String status, {
    String error = '',
  }) async {
    if (![
          'preparing',
          'paused',
          'waiting',
          'running',
          'complete',
          'failed',
          'stale',
        ].contains(status) ||
        error.length > 2000) {
      throw ArgumentError('解析状态无效');
    }
    await customStatement(
      'UPDATE analysis_jobs SET status=?,error=?,updated=? WHERE id=?',
      [status, error, DateTime.now().toUtc().toIso8601String(), id],
    );
  }

  Future<void> markAnalysisRead(int jobId, List<SourceRange> ranges) async {
    for (final range in mergeRanges(ranges)) {
      await customStatement(
        '''UPDATE analysis_segments SET status='eligible' WHERE job_id=? AND status='pending'
        AND start>=COALESCE((SELECT MAX(start) FROM analysis_segments WHERE job_id=? AND start<=?),0) AND start<?''',
        [jobId, jobId, range.start, range.end],
      );
    }
  }

  Future<StoredAnalysisSegment?> nextAnalysisSegment(
    int jobId, {
    required bool full,
  }) async {
    final row = await customSelect(
      '''SELECT * FROM analysis_segments WHERE job_id=?
      AND status ${full ? "IN ('pending','eligible')" : "='eligible'"} ORDER BY ordinal LIMIT 1''',
      variables: [Variable(jobId)],
    ).getSingleOrNull();
    return row == null ? null : StoredAnalysisSegment(row);
  }

  Future<void> updateAnalysisSegment(int id, String status) async {
    if (![
      'pending',
      'eligible',
      'running',
      'complete',
      'skipped',
      'failed',
    ].contains(status)) {
      throw ArgumentError('解析分段状态无效');
    }
    await customStatement('UPDATE analysis_segments SET status=? WHERE id=?', [
      status,
      id,
    ]);
  }

  Future<({int total, int complete, int failed, int units})> analysisProgress(
    int jobId,
  ) async {
    final row = await customSelect(
      '''SELECT COUNT(*) total,
      COALESCE(SUM(CASE WHEN status IN ('complete','skipped') THEN 1 ELSE 0 END),0) complete,
      COALESCE(SUM(CASE WHEN status='failed' THEN 1 ELSE 0 END),0) failed,
      COALESCE(SUM(CASE WHEN status IN ('complete','skipped') THEN end-start ELSE 0 END),0) units
      FROM analysis_segments WHERE job_id=?''',
      variables: [Variable(jobId)],
    ).getSingle();
    return (
      total: row.read<int>('total'),
      complete: row.read<int>('complete'),
      failed: row.read<int>('failed'),
      units: row.read<int>('units'),
    );
  }

  Future<({int failed, int retried, int cancelled, int interrupted})>
  analysisAttemptStates(int jobId) async {
    final where = _UsageWhere(null, AiUsageFilter(analysisJobId: jobId));
    final row = await customSelect(
      '''SELECT
      COALESCE(SUM(CASE WHEN u.state='failed' THEN 1 ELSE 0 END),0) failed,
      COALESCE(SUM(CASE WHEN u.state='retried' THEN 1 ELSE 0 END),0) retried,
      COALESCE(SUM(CASE WHEN u.state='cancelled' THEN 1 ELSE 0 END),0) cancelled,
      COALESCE(SUM(CASE WHEN u.state='interrupted' THEN 1 ELSE 0 END),0) interrupted
      ${where.from} WHERE ${where.sql}''',
      variables: where.variables,
    ).getSingle();
    return (
      failed: row.read<int>('failed'),
      retried: row.read<int>('retried'),
      cancelled: row.read<int>('cancelled'),
      interrupted: row.read<int>('interrupted'),
    );
  }

  Future<int> createAnalysisOutput(
    int segmentId,
    String inputHash,
    Map<String, dynamic> source,
    Map<String, dynamic> profile,
    Map<String, dynamic> settings,
  ) async {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(inputHash)) {
      throw ArgumentError('解析输入指纹无效');
    }
    final now = DateTime.now().toUtc().toIso8601String();
    return transaction(() async {
      final row = await customSelect(
        '''SELECT s.*,j.book_id FROM analysis_segments s
        JOIN analysis_jobs j ON j.id=s.job_id WHERE s.id=?''',
        variables: [Variable(segmentId)],
      ).getSingleOrNull();
      if (row == null ||
          ![
            'pending',
            'eligible',
            'failed',
          ].contains(row.read<String>('status'))) {
        throw StateError('分段不可开始，旧结果保留');
      }
      final proof = _analysisProof(source);
      final canonical = await selection(proof.bookId, proof.start, proof.end);
      if (proof.bookId != row.read<int>('book_id') ||
          proof.start != row.read<int>('start') ||
          proof.end != row.read<int>('end') ||
          sha256.convert(utf8.encode(proof.text)).toString() !=
              row.read<String>('source_hash') ||
          canonical.text != proof.text ||
          canonical.displayText != proof.displayText ||
          proof.displayText.trim().isEmpty) {
        throw StateError('解析原文凭据已变化');
      }
      final id = await customInsert(
        '''INSERT INTO analysis_outputs
        (segment_id,input_hash,source_json,profile_json,settings_json,status,created,updated) VALUES(?,?,?,?,?,'running',?,?)''',
        variables: [
          Variable(segmentId),
          Variable(inputHash),
          Variable(jsonEncode(source)),
          Variable(jsonEncode(profile)),
          Variable(jsonEncode(settings)),
          Variable(now),
          Variable(now),
        ],
      );
      await updateAnalysisSegment(segmentId, 'running');
      return id;
    });
  }

  Future<void> checkpointAnalysisOutput(
    int id,
    String content,
    String status, {
    String error = '',
    int? usage,
  }) async {
    if (content.length > 24000 ||
        error.length > 2000 ||
        ![
          'running',
          'complete',
          'failed',
          'stopped',
          'paused',
        ].contains(status) ||
        (usage != null && usage < 0)) {
      throw ArgumentError('解析输出状态无效');
    }
    if (status == 'complete') throw ArgumentError('完成结果必须通过资料校验后保存');
    await transaction(() async {
      final row = await customSelect(
        'SELECT segment_id FROM analysis_outputs WHERE id=? AND status=\'running\'',
        variables: [Variable(id)],
      ).getSingleOrNull();
      if (row == null) throw StateError('解析输出已结束');
      await customStatement(
        'UPDATE analysis_outputs SET content=?,status=?,error=?,usage=?,updated=? WHERE id=?',
        [
          content,
          status,
          error,
          usage,
          DateTime.now().toUtc().toIso8601String(),
          id,
        ],
      );
      if (status != 'running') {
        await updateAnalysisSegment(row.read<int>('segment_id'), 'failed');
      }
    });
  }

  Future<void> finishAnalysisOutput(
    int id,
    String content,
    String summary,
    List<Map<String, Object>> facts, {
    int? usage,
  }) async {
    if (content.length > 24000 ||
        summary.length > 300 ||
        facts.length > 8 ||
        (usage != null && usage < 0)) {
      throw ArgumentError('解析资料超限');
    }
    await transaction(() async {
      final row = await customSelect(
        "SELECT segment_id,source_json FROM analysis_outputs WHERE id=? AND status='running'",
        variables: [Variable(id)],
      ).getSingleOrNull();
      if (row == null) throw StateError('解析输出已结束');
      final proof = _analysisProof(
        jsonDecode(row.read<String>('source_json')) as Map<String, dynamic>,
      );
      for (final fact in facts) {
        bool validText(String key, int max) =>
            fact[key] is String &&
            (fact[key] as String).trim().isNotEmpty &&
            (fact[key] as String).length <= max;
        if (!materialKinds.contains(fact['kind']) ||
            !validText('name', 40) ||
            !validText('text', 100) ||
            !validText('quote', 80) ||
            !proof.displayText.contains(fact['quote'] as String) ||
            !['explicit', 'inference'].contains(fact['certainty']) ||
            (fact['kind'] == '伏笔' && fact['certainty'] != 'inference')) {
          throw ArgumentError('解析资料缺少有效原文依据');
        }
      }
      for (var i = 0; i < facts.length; i++) {
        final fact = facts[i];
        await customStatement(
          'INSERT INTO analysis_facts VALUES(?,?,?,?,?,?,?)',
          [
            id,
            i,
            fact['kind'],
            fact['name'],
            fact['text'],
            fact['quote'],
            fact['certainty'] == 'inference' ? 1 : 0,
          ],
        );
      }
      await customStatement(
        "UPDATE analysis_outputs SET content=?,summary=?,status='complete',usage=?,updated=? WHERE id=?",
        [content, summary, usage, DateTime.now().toUtc().toIso8601String(), id],
      );
      await updateAnalysisSegment(row.read<int>('segment_id'), 'complete');
      await _indexAnalysisOutput(id);
    });
  }

  Future<List<StoredAnalysisOutput>> analysisOutputs(
    int segmentId, {
    int? before,
  }) async => [
    for (final row in await customSelect(
      '''SELECT * FROM analysis_outputs WHERE segment_id=?
      ${before == null ? '' : 'AND id<?'} ORDER BY id DESC LIMIT 20''',
      variables: [Variable(segmentId), if (before != null) Variable(before)],
    ).get())
      StoredAnalysisOutput(row),
  ];

  /// Reuse requires identical model/settings messages and the same book,
  /// coordinates and exact filtering snapshot. The destination must belong to
  /// the current revision; an older job may supply a still-identical packet.
  /// Reuse creates a new immutable version, never un-stales an old job, and
  /// incurs no new usage attempt.
  Future<bool> reuseAnalysisOutput(
    int destination,
    String inputHash,
  ) => transaction(() async {
    final target = await customSelect(
      '''SELECT o.source_json,o.input_hash,o.profile_json,o.settings_json,
      s.start,s.end,j.book_id,j.revision
      FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id
      JOIN analysis_jobs j ON j.id=s.job_id WHERE o.id=? AND o.status='running'
      AND j.status!='stale' ''',
      variables: [Variable(destination)],
    ).getSingleOrNull();
    if (target == null || target.read<String>('input_hash') != inputHash) {
      return false;
    }
    final revision = (await analysisOptions(target.read<int>('book_id')))
        .revision;
    if (revision != target.read<int>('revision')) return false;
    final row = await customSelect(
      '''SELECT o.* FROM analysis_outputs o
      JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id
      WHERE o.input_hash=? AND o.status='complete' AND o.id<?
      AND j.book_id=? AND o.profile_json=? AND o.settings_json=?
      AND s.start=? AND s.end=? AND o.source_json=? ORDER BY o.id DESC LIMIT 1''',
      variables: [
        Variable(inputHash),
        Variable(destination),
        Variable(target.read<int>('book_id')),
        Variable(target.read<String>('profile_json')),
        Variable(target.read<String>('settings_json')),
        Variable(target.read<int>('start')),
        Variable(target.read<int>('end')),
        Variable(target.read<String>('source_json')),
      ],
    ).getSingleOrNull();
    if (row == null) return false;
    final previous = StoredAnalysisOutput(row);
    final proof = _analysisProof(previous.source);
    final canonical = await selection(proof.bookId, proof.start, proof.end);
    if (canonical.text != proof.text ||
        canonical.displayText != proof.displayText) {
      return false;
    }
    final facts = await customSelect(
      'SELECT * FROM analysis_facts WHERE output_id=? ORDER BY ordinal LIMIT 8',
      variables: [Variable(previous.id)],
    ).get();
    await finishAnalysisOutput(
      destination,
      previous.content,
      previous.summary,
      [
        for (final fact in facts)
          {
            'kind': fact.read<String>('kind'),
            'name': fact.read<String>('name'),
            'text': fact.read<String>('body'),
            'quote': fact.read<String>('quote'),
            'certainty': fact.read<int>('inferred') == 1
                ? 'inference'
                : 'explicit',
          },
      ],
    );
    await customStatement(
      'UPDATE analysis_outputs SET reused_from=? WHERE id=?',
      [previous.id, destination],
    );
    return true;
  });

  Future<void> recoverAnalysisTasks() async {
    await customStatement(
      "UPDATE analysis_jobs SET status='paused',error='上次解析已暂停，请手动继续',updated=? WHERE status IN ('preparing','waiting','running')",
      [DateTime.now().toUtc().toIso8601String()],
    );
    await customStatement(
      "UPDATE analysis_outputs SET status='paused',error='上次请求已中断，部分输出保留',updated=? WHERE status='running'",
      [DateTime.now().toUtc().toIso8601String()],
    );
    await customStatement(
      "UPDATE analysis_segments SET status='failed' WHERE status='running'",
    );
  }
}

SourceSelection _analysisProof(Map<String, dynamic> source) {
  if (source['bookId'] is! int ||
      source['start'] is! int ||
      source['end'] is! int ||
      source['text'] is! String ||
      source['hidden'] is! List) {
    throw const FormatException('解析原文凭据无效');
  }
  final start = source['start'] as int,
      end = source['end'] as int,
      text = source['text'] as String;
  if (start < 0 ||
      end <= start ||
      end - start != text.length ||
      text.length > 2048) {
    throw const FormatException('解析原文范围无效');
  }
  final hidden = <SourceRange>[];
  for (final value in source['hidden'] as List) {
    if (value is! List ||
        value.length != 2 ||
        value[0] is! int ||
        value[1] is! int ||
        (value[0] as int) < start ||
        (value[1] as int) > end ||
        (value[1] as int) <= (value[0] as int)) {
      throw const FormatException('解析过滤范围无效');
    }
    hidden.add(SourceRange(value[0] as int, value[1] as int));
  }
  return SourceSelection(
    source['bookId'] as int,
    start,
    end,
    text,
    hidden: hidden,
  );
}
