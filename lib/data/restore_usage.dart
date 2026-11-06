import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

/// A single ledger attempt can be visible in more than one explicitly copied
/// library book. Global totals count the canonical attempt only once. Owner
/// positions keep per-book history order independent of that canonical row ID.
const restoreUsageSchema = <String>[
  '''CREATE TABLE IF NOT EXISTS restore_usage_origins (
    archive_sha256 TEXT NOT NULL CHECK(length(archive_sha256)=64 AND archive_sha256 NOT GLOB '*[^0-9a-f]*'),
    source_call_id TEXT NOT NULL CHECK(length(source_call_id) BETWEEN 1 AND 128),
    source_attempt INTEGER NOT NULL CHECK(source_attempt BETWEEN 1 AND 100),
    attempt_id INTEGER NOT NULL REFERENCES ai_usage_attempts(id) ON DELETE CASCADE,
    PRIMARY KEY(archive_sha256,source_call_id,source_attempt)) WITHOUT ROWID''',
  'CREATE INDEX IF NOT EXISTS restore_usage_attempt ON restore_usage_origins(attempt_id)',
  'CREATE INDEX IF NOT EXISTS restore_usage_origin_call ON restore_usage_origins(source_call_id,source_attempt)',
  '''CREATE TABLE IF NOT EXISTS restored_usage_links (
    id INTEGER PRIMARY KEY CHECK(id>0),
    attempt_id INTEGER NOT NULL REFERENCES ai_usage_attempts(id) ON DELETE CASCADE,
    book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
    analysis_job_id INTEGER REFERENCES analysis_jobs(id) ON DELETE CASCADE,
    report_id INTEGER REFERENCES reports(id) ON DELETE CASCADE,
    UNIQUE(attempt_id,book_id))''',
  'CREATE INDEX IF NOT EXISTS restored_usage_book ON restored_usage_links(book_id,id)',
  'CREATE INDEX IF NOT EXISTS restored_usage_job ON restored_usage_links(analysis_job_id,id)',
  'CREATE INDEX IF NOT EXISTS restored_usage_report ON restored_usage_links(report_id,id)',
];

const usageLedgerColumns = <String>[
  'id',
  'analysis_job_id',
  'report_id',
  'book_id',
  'call_id',
  'attempt',
  'task',
  'profile_id',
  'profile_name',
  'model',
  'input_bytes',
  'message_count',
  'output_bytes',
  'output_limit',
  'reported_total',
  'reported_input',
  'reported_output',
  'reported_cached_input',
  'pricing_json',
  'state',
  'started',
  'updated',
];

class RestoreUsageLedger {
  RestoreUsageLedger(this.db);
  final Database db;

  int get maxPosition =>
      db.select(
            '''SELECT MAX(n) n FROM (
    SELECT COALESCE(MAX(id),0) n FROM ai_usage_attempts
    UNION ALL SELECT COALESCE(MAX(id),0) n FROM restored_usage_links)''',
          ).single['n']
          as int;

  static void _archive(String archive) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(archive)) {
      throw const FormatException('恢复用量来源指纹无效');
    }
  }

  String canonicalCallId(String archiveSha, String oldCall) {
    _archive(archiveSha);
    if (oldCall.isEmpty || oldCall.length > 128) {
      throw const FormatException('恢复用量请求身份无效');
    }
    return 'restore_${sha256.convert(utf8.encode('$archiveSha\n$oldCall'))}';
  }

  /// Read-only conflict discovery. Original request identity or a verified
  /// provenance chain can prove sameness; book numbers and titles cannot.
  int? existingAttempt(
    String archiveSha,
    Map<String, Object?> row, {
    Database? incoming,
  }) {
    _archive(archiveSha);
    final call = row['call_id'], attempt = row['attempt'];
    if (call is! String ||
        call.isEmpty ||
        call.length > 128 ||
        attempt is! int ||
        attempt < 1 ||
        attempt > 100) {
      throw const FormatException('恢复用量请求或尝试身份无效');
    }
    final candidates = <int>{};
    void origin(String archive, String sourceCall, int sourceAttempt) {
      final found = db.select(
        '''SELECT attempt_id FROM restore_usage_origins
        WHERE archive_sha256=? AND source_call_id=? AND source_attempt=?''',
        [archive, sourceCall, sourceAttempt],
      );
      if (found.isNotEmpty) candidates.add(found.single['attempt_id'] as int);
    }

    origin(archiveSha, call, attempt);
    for (final previous in db.select(
      '''SELECT DISTINCT attempt_id
      FROM restore_usage_origins WHERE source_call_id=? AND source_attempt=?''',
      [call, attempt],
    )) {
      candidates.add(previous['attempt_id'] as int);
    }
    if (incoming != null &&
        incoming
            .select(
              "SELECT 1 FROM sqlite_master WHERE type='table' AND name='restore_usage_origins'",
            )
            .isNotEmpty) {
      for (final previous in incoming.select(
        '''SELECT archive_sha256,source_call_id,source_attempt
        FROM restore_usage_origins WHERE attempt_id=?''',
        [row['id']],
      )) {
        origin(
          previous['archive_sha256'] as String,
          previous['source_call_id'] as String,
          previous['source_attempt'] as int,
        );
      }
    }
    for (final found in db.select(
      '''SELECT id FROM ai_usage_attempts
      WHERE call_id IN (?,?) AND attempt=?''',
      [call, canonicalCallId(archiveSha, call), attempt],
    )) {
      candidates.add(found['id'] as int);
    }
    if (candidates.length > 1) {
      throw const FormatException('同一历史请求存在多个不一致的用量身份');
    }
    if (candidates.isEmpty) return null;
    final id = candidates.single;
    final existing = db.select('SELECT * FROM ai_usage_attempts WHERE id=?', [
      id,
    ]);
    if (existing.isEmpty) throw const FormatException('恢复用量来源失去原记录');
    _compatible(existing.single, row);
    return id;
  }

  static const _fixedPayload = <String>[
    'attempt',
    'task',
    'profile_name',
    'model',
    'input_bytes',
    'message_count',
    'output_limit',
    'started',
    'pricing_json',
  ];
  static const _reported = <String>[
    'reported_total',
    'reported_input',
    'reported_output',
    'reported_cached_input',
  ];

  static void _compatible(
    Map<String, Object?> existing,
    Map<String, Object?> row,
  ) {
    for (final key in _fixedPayload) {
      if (existing[key] != row[key]) {
        throw FormatException('同一历史请求的用量资料不一致：$key');
      }
    }
    for (final key in _reported) {
      if (existing[key] != null &&
          row[key] != null &&
          existing[key] != row[key]) {
        throw FormatException('同一历史请求的提供商用量不一致：$key');
      }
    }
  }

  /// Called in the staged merge transaction after the canonical row exists.
  /// Newer known provider counts can complete a previously interrupted local
  /// snapshot; conflicting known counts never overwrite existing evidence.
  void recordOrigin(
    String archiveSha,
    Map<String, Object?> originalRow,
    int canonicalId,
  ) {
    _archive(archiveSha);
    final existing = db.select('SELECT * FROM ai_usage_attempts WHERE id=?', [
      canonicalId,
    ]);
    if (existing.isEmpty) throw const FormatException('恢复用量缺少标准记录');
    _compatible(existing.single, originalRow);
    final state = existing.single['state'] as String;
    final incomingState = originalRow['state'] as String;
    final resolvedState = (state == 'running' || state == 'interrupted')
        ? incomingState == 'running'
              ? 'interrupted'
              : incomingState
        : state;
    db.execute(
      '''UPDATE ai_usage_attempts SET output_bytes=MAX(output_bytes,?),
      reported_total=COALESCE(reported_total,?),reported_input=COALESCE(reported_input,?),
      reported_output=COALESCE(reported_output,?),reported_cached_input=COALESCE(reported_cached_input,?),
      state=?,updated=MAX(updated,?) WHERE id=?''',
      [
        originalRow['output_bytes'],
        originalRow['reported_total'],
        originalRow['reported_input'],
        originalRow['reported_output'],
        originalRow['reported_cached_input'],
        resolvedState,
        originalRow['updated'],
        canonicalId,
      ],
    );
    db.execute(
      '''INSERT OR IGNORE INTO restore_usage_origins VALUES(?,?,?,?)''',
      [archiveSha, originalRow['call_id'], originalRow['attempt'], canonicalId],
    );
    final found = db.select(
      '''SELECT attempt_id FROM restore_usage_origins
      WHERE archive_sha256=? AND source_call_id=? AND source_attempt=?''',
      [archiveSha, originalRow['call_id'], originalRow['attempt']],
    );
    if (found.single['attempt_id'] != canonicalId) {
      throw const FormatException('恢复用量来源不能指向其他历史请求');
    }
  }

  void addOwnerLink(
    int canonicalId, {
    required int ownerUsageId,
    required int bookId,
    int? analysisJobId,
    int? reportId,
  }) {
    final original = db.select('SELECT id FROM ai_usage_attempts WHERE id=?', [
      canonicalId,
    ]);
    if (original.isEmpty || ownerUsageId <= 0 || bookId <= 0) {
      throw const FormatException('恢复用量关联身份无效');
    }
    for (final (table, id) in [
      ('analysis_jobs', analysisJobId),
      ('reports', reportId),
    ]) {
      if (id != null &&
          db.select('SELECT 1 FROM $table WHERE id=? AND book_id=?', [
            id,
            bookId,
          ]).isEmpty) {
        throw const FormatException('恢复用量关联与所属书籍不一致');
      }
    }
    final other = db.select(
      'SELECT id FROM ai_usage_attempts WHERE id=? AND id<>?',
      [ownerUsageId, canonicalId],
    );
    if (other.isNotEmpty) throw const FormatException('恢复用量位置与其他请求冲突');
    final previous = db.select(
      'SELECT * FROM restored_usage_links WHERE attempt_id=? AND book_id=?',
      [canonicalId, bookId],
    );
    if (previous.isNotEmpty) {
      if (previous.single['analysis_job_id'] != analysisJobId ||
          previous.single['report_id'] != reportId) {
        throw const FormatException('恢复用量已有不同的任务归属');
      }
      return;
    }
    db.execute('INSERT INTO restored_usage_links VALUES(?,?,?,?,?)', [
      ownerUsageId,
      canonicalId,
      bookId,
      analysisJobId,
      reportId,
    ]);
  }
}

void validateRestoreUsage(Database db) {
  for (final sql in [
    '''SELECT 1 FROM restore_usage_origins o LEFT JOIN ai_usage_attempts u ON u.id=o.attempt_id
      WHERE u.id IS NULL OR typeof(o.archive_sha256)<>'text'
      OR length(o.archive_sha256)<>64 OR o.archive_sha256 GLOB '*[^0-9a-f]*'
      OR typeof(o.source_call_id)<>'text' OR length(o.source_call_id) NOT BETWEEN 1 AND 128
      OR typeof(o.source_attempt)<>'integer' OR o.source_attempt NOT BETWEEN 1 AND 100 LIMIT 1''',
    '''SELECT 1 FROM restored_usage_links l LEFT JOIN ai_usage_attempts u ON u.id=l.attempt_id
      LEFT JOIN books b ON b.id=l.book_id WHERE u.id IS NULL OR b.id IS NULL
      OR typeof(l.id)<>'integer' OR l.id<=0 LIMIT 1''',
    '''SELECT 1 FROM restored_usage_links l JOIN ai_usage_attempts u ON u.id=l.id
      WHERE u.id<>l.attempt_id LIMIT 1''',
    '''SELECT 1 FROM restored_usage_links l LEFT JOIN analysis_jobs j ON j.id=l.analysis_job_id
      WHERE l.analysis_job_id IS NOT NULL AND (j.id IS NULL OR j.book_id<>l.book_id) LIMIT 1''',
    '''SELECT 1 FROM restored_usage_links l LEFT JOIN reports r ON r.id=l.report_id
      WHERE l.report_id IS NOT NULL AND (r.id IS NULL OR r.book_id<>l.book_id) LIMIT 1''',
  ]) {
    if (db.select(sql).isNotEmpty) throw const FormatException('恢复的共享用量关系无效');
  }
}
