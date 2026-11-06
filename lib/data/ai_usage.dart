part of 'reader_store.dart';

class AiUsageFilter {
  const AiUsageFilter({
    this.profileId,
    this.task,
    this.from,
    this.until,
    this.afterId = 0,
    this.analysisJobId,
    this.reportId,
    this.includeBookVersions = false,
  });
  final String? profileId, task;
  final DateTime? from, until;
  final int afterId;
  final int? analysisJobId;
  final int? reportId;
  final bool includeBookVersions;
  void validate() {
    if (afterId < 0 ||
        (analysisJobId != null && analysisJobId! < 1) ||
        (reportId != null && reportId! < 1) ||
        (profileId != null &&
            !RegExp(r'^[a-zA-Z0-9_-]{1,200}$').hasMatch(profileId!)) ||
        (task != null &&
            !RegExp(r'^[a-zA-Z][a-zA-Z0-9_]{0,63}$').hasMatch(task!)) ||
        (from != null && until != null && !from!.isBefore(until!))) {
      throw ArgumentError('用量筛选条件无效');
    }
  }
}

class _UsageWhere {
  _UsageWhere(int? bookId, AiUsageFilter filter, {int? before}) {
    filter.validate();
    final linkClauses = <String>['l.attempt_id=c.id'];
    void linkBook() {
      if (bookId == null) return;
      if (filter.includeBookVersions) {
        linkClauses.add(
          '''l.book_id IN (SELECT ? UNION ALL
          SELECT book_id FROM book_versions WHERE family_id=
          (SELECT family_id FROM book_versions WHERE book_id=?) AND book_id<>?)''',
        );
        _sourceVariables.addAll([
          Variable(bookId),
          Variable(bookId),
          Variable(bookId),
        ]);
      } else {
        linkClauses.add('l.book_id=?');
        _sourceVariables.add(Variable(bookId));
      }
    }

    if (bookId != null ||
        filter.analysisJobId != null ||
        filter.reportId != null) {
      linkBook();
      if (filter.analysisJobId != null) {
        linkClauses.add('l.analysis_job_id=?');
        _sourceVariables.add(Variable(filter.analysisJobId));
      }
      if (filter.reportId != null) {
        linkClauses.add('l.report_id=?');
        _sourceVariables.add(Variable(filter.reportId));
      }
      final columns = [
        for (final column in usageLedgerColumns)
          ['id', 'book_id', 'analysis_job_id', 'report_id'].contains(column)
              ? 'CASE WHEN a.id IS NULL THEN c.$column ELSE a.$column END AS $column'
              : 'c.$column',
      ];
      from = '''FROM (SELECT ${columns.join(',')} FROM ai_usage_attempts c
        LEFT JOIN restored_usage_links a ON a.id=(SELECT MAX(l.id)
        FROM restored_usage_links l WHERE ${linkClauses.join(' AND ')})) u''';
    } else {
      from = 'FROM ai_usage_attempts u';
    }
    if (bookId != null) {
      if (filter.includeBookVersions) {
        clauses.add(
          '''u.book_id IN (SELECT ? UNION ALL
          SELECT book_id FROM book_versions WHERE family_id=
          (SELECT family_id FROM book_versions WHERE book_id=?) AND book_id<>?)''',
        );
        _whereVariables.addAll([
          Variable(bookId),
          Variable(bookId),
          Variable(bookId),
        ]);
      } else {
        clauses.add('u.book_id=?');
        _whereVariables.add(Variable(bookId));
      }
    }
    if (filter.profileId != null) {
      clauses.add('u.profile_id=?');
      _whereVariables.add(Variable(filter.profileId!));
    }
    if (filter.task != null) {
      clauses.add('u.task=?');
      _whereVariables.add(Variable(filter.task!));
    }
    if (filter.afterId > 0) {
      clauses.add('u.id>?');
      _whereVariables.add(Variable(filter.afterId));
    }
    if (filter.analysisJobId != null) {
      clauses.add('u.analysis_job_id=?');
      _whereVariables.add(Variable(filter.analysisJobId!));
    }
    if (filter.reportId != null) {
      clauses.add('u.report_id=?');
      _whereVariables.add(Variable(filter.reportId!));
    }
    if (before != null) {
      clauses.add('u.id<?');
      _whereVariables.add(Variable(before));
    }
    // Pad Dart's 3- or 6-digit UTC fractions before comparison. Julian dates
    // round sub-millisecond boundaries and can lose the last instant of a day.
    const timestamp =
        "(substr(u.started,1,19)||'.'||substr(substr(u.started,21,length(u.started)-21)||'000000',1,6))";
    String canonical(DateTime time) =>
        time.toUtc().toIso8601String().replaceFirst('Z', '').padRight(26, '0');
    if (filter.from != null) {
      clauses.add('$timestamp>=?');
      _whereVariables.add(Variable(canonical(filter.from!)));
    }
    if (filter.until != null) {
      clauses.add('$timestamp<?');
      _whereVariables.add(Variable(canonical(filter.until!)));
    }
  }
  final clauses = <String>['1=1'];
  final _whereVariables = <Variable>[];
  final _sourceVariables = <Variable>[];
  late final String from;
  List<Variable> get variables => [..._sourceVariables, ..._whereVariables];
  String get sql => clauses.join(' AND ');
}

class AiUsageTotals {
  const AiUsageTotals({
    required this.calls,
    required this.attempts,
    required this.reportedTokens,
    required this.reportedAttempts,
    required this.unknownAttempts,
    required this.estimatedTextMin,
    required this.estimatedTextMax,
    required this.pendingAttempts,
    this.reportedInputTokens = 0,
    this.reportedOutputTokens = 0,
    this.inputReportedAttempts = 0,
    this.outputReportedAttempts = 0,
  });
  final int calls, attempts, reportedTokens, reportedAttempts, unknownAttempts;
  final int estimatedTextMin, estimatedTextMax, pendingAttempts;
  final int reportedInputTokens,
      reportedOutputTokens,
      inputReportedAttempts,
      outputReportedAttempts;
}

class AiCurrencyCost {
  const AiCurrencyCost(this.amount, this.attempts);
  final ApproximateCost amount;
  final int attempts;
}

class AiUsageCosts {
  const AiUsageCosts(this.currencies, this.pricedAttempts);
  final List<AiCurrencyCost> currencies;
  final int pricedAttempts;
}

class AiUsageAttempt {
  AiUsageAttempt(QueryRow row)
    : id = row.read<int>('id'),
      bookId = row.readNullable<int>('book_id'),
      callId = row.read<String>('call_id'),
      attempt = row.read<int>('attempt'),
      task = row.read<String>('task'),
      profileId = row.read<String>('profile_id'),
      profileName = row.read<String>('profile_name'),
      model = row.read<String>('model'),
      inputBytes = row.read<int>('input_bytes'),
      messageCount = row.read<int>('message_count'),
      outputBytes = row.read<int>('output_bytes'),
      outputLimit = row.read<int>('output_limit'),
      reportedTotal = row.readNullable<int>('reported_total'),
      reportedInput = row.readNullable<int>('reported_input'),
      reportedOutput = row.readNullable<int>('reported_output'),
      reportedCachedInput = row.readNullable<int>('reported_cached_input'),
      pricing = row.readNullable<String>('pricing_json') == null
          ? null
          : ApiPricing.fromJson(
              jsonDecode(row.read<String>('pricing_json')) as Map,
            ),
      state = row.read<String>('state'),
      started = row.read<String>('started'),
      updated = row.read<String>('updated'),
      bookTitle = row.read<String>('book_title');
  final int id, attempt, inputBytes, messageCount, outputBytes, outputLimit;
  final int? reportedTotal,
      bookId,
      reportedInput,
      reportedOutput,
      reportedCachedInput;
  final ApiPricing? pricing;
  bool get reportedCountsConsistent =>
      reportedTotal == null ||
      reportedInput == null ||
      reportedOutput == null ||
      reportedTotal == reportedInput! + reportedOutput!;
  ApproximateCost? get approximateCharge =>
      pricing?.model == model &&
          reportedCountsConsistent &&
          reportedInput != null &&
          reportedOutput != null
      ? pricing!.estimate(
          inputLow: reportedInput!,
          inputHigh: reportedInput!,
          outputLow: reportedOutput!,
          outputHigh: reportedOutput!,
        )
      : null;
  final String callId,
      task,
      profileId,
      profileName,
      model,
      state,
      started,
      updated;
  final String bookTitle;
  int get estimatedTextMin =>
      (inputBytes + outputBytes + 5) ~/ 6 + messageCount * 3;
  int get estimatedTextMax => inputBytes + outputBytes + messageCount * 16 + 32;
}

extension AiUsageStore on ReaderStore {
  Future<void> _createAiUsage() async {
    await customStatement('''CREATE TABLE ai_usage_attempts (
      id INTEGER PRIMARY KEY,
      analysis_job_id INTEGER REFERENCES analysis_jobs(id),
      report_id INTEGER REFERENCES reports(id),
      book_id INTEGER REFERENCES books(id),
      call_id TEXT NOT NULL, attempt INTEGER NOT NULL CHECK(attempt>=1 AND attempt<=100),
      task TEXT NOT NULL, profile_id TEXT NOT NULL, profile_name TEXT NOT NULL, model TEXT NOT NULL,
      input_bytes INTEGER NOT NULL CHECK(input_bytes>=0), message_count INTEGER NOT NULL CHECK(message_count>=0),
      output_bytes INTEGER NOT NULL DEFAULT 0 CHECK(output_bytes>=0),
      output_limit INTEGER NOT NULL CHECK(output_limit>=0),
      reported_total INTEGER CHECK(reported_total>=0),
      reported_input INTEGER CHECK(reported_input>=0),
      reported_output INTEGER CHECK(reported_output>=0),
      reported_cached_input INTEGER CHECK(reported_cached_input>=0),
      pricing_json TEXT,
      state TEXT NOT NULL CHECK(state IN ('running','complete','failed','cancelled','retried','interrupted')),
      started TEXT NOT NULL, updated TEXT NOT NULL,
      UNIQUE(call_id,attempt))''');
    await customStatement(
      'CREATE INDEX ai_usage_book_order ON ai_usage_attempts(book_id,id)',
    );
    await customStatement(
      'CREATE INDEX ai_usage_job_order ON ai_usage_attempts(analysis_job_id,id)',
    );
    await customStatement(
      'CREATE INDEX ai_usage_report_order ON ai_usage_attempts(report_id,id)',
    );
  }

  Future<int> beginUsageAttempt({
    required int? bookId,
    required String callId,
    required int attempt,
    required String task,
    required String profileId,
    required String profileName,
    required String model,
    required int inputBytes,
    required int messageCount,
    required int outputLimit,
    int? analysisJobId,
    int? reportId,
    ApiPricing? pricing,
  }) async {
    pricing?.validate();
    if (pricing != null && pricing.model != model) {
      throw ArgumentError("单价模型与请求模型不一致");
    }
    if (callId.isEmpty ||
        callId.length > 128 ||
        attempt < 1 ||
        attempt > 100 ||
        task.isEmpty ||
        task.length > 64 ||
        profileId.length > 200 ||
        profileName.length > 100 ||
        model.isEmpty ||
        model.length > 200 ||
        inputBytes < 0 ||
        messageCount < 0 ||
        outputLimit < 0 ||
        outputLimit > 1000000 ||
        (analysisJobId != null && analysisJobId < 1) ||
        (reportId != null && reportId < 1)) {
      throw ArgumentError('AI 用量记录参数无效');
    }
    if (analysisJobId != null) {
      final job = await analysisJob(analysisJobId);
      if (job == null || job.bookId != bookId) throw StateError('解析任务与本书不一致');
    }
    if (reportId != null && (await report(reportId))?.bookId != bookId) {
      throw StateError('报告与本书不一致');
    }
    final now = DateTime.now().toUtc().toIso8601String();
    return customInsert(
      '''INSERT INTO ai_usage_attempts
      (id,book_id,call_id,attempt,task,profile_id,profile_name,model,input_bytes,message_count,output_limit,state,started,updated,analysis_job_id,report_id,pricing_json)
      VALUES((SELECT MAX(n)+1 FROM (
        SELECT COALESCE(MAX(id),0) n FROM ai_usage_attempts
        UNION ALL SELECT COALESCE(MAX(id),0) n FROM restored_usage_links)),
        ?,?,?,?,?,?,?,?,?,?,'running',?,?,?,?,?)''',
      variables: [
        Variable<int>(bookId),
        Variable(callId),
        Variable(attempt),
        Variable(task),
        Variable(profileId),
        Variable(profileName),
        Variable(model),
        Variable(inputBytes),
        Variable(messageCount),
        Variable(outputLimit),
        Variable(now),
        Variable(now),
        Variable<int>(analysisJobId),
        Variable<int>(reportId),
        Variable<String>(pricing == null ? null : jsonEncode(pricing.toJson())),
      ],
    );
  }

  Future<void> updateUsageAttempt(
    int id, {
    required int outputBytes,
    int? reportedTotal,
    int? reportedInput,
    int? reportedOutput,
    int? reportedCachedInput,
    String state = 'running',
  }) async {
    if (outputBytes < 0 ||
        [
          reportedTotal,
          reportedInput,
          reportedOutput,
          reportedCachedInput,
        ].any((n) => n != null && (n < 0 || n > 1000000000000)) ||
        ![
          'running',
          'complete',
          'failed',
          'cancelled',
          'retried',
          'interrupted',
        ].contains(state)) {
      throw ArgumentError('AI 用量更新无效');
    }
    await customStatement(
      '''UPDATE ai_usage_attempts SET output_bytes=MAX(output_bytes,?),
      reported_total=CASE WHEN ? IS NULL THEN reported_total
        WHEN reported_total IS NULL THEN ? ELSE MAX(reported_total,?) END,
      reported_input=CASE WHEN ? IS NULL THEN reported_input WHEN reported_input IS NULL THEN ? ELSE MAX(reported_input,?) END,
      reported_output=CASE WHEN ? IS NULL THEN reported_output WHEN reported_output IS NULL THEN ? ELSE MAX(reported_output,?) END,
      reported_cached_input=CASE WHEN ? IS NULL THEN reported_cached_input WHEN reported_cached_input IS NULL THEN ? ELSE MAX(reported_cached_input,?) END,
      state=?,updated=? WHERE id=?''',
      [
        outputBytes,
        reportedTotal,
        reportedTotal,
        reportedTotal,
        reportedInput,
        reportedInput,
        reportedInput,
        reportedOutput,
        reportedOutput,
        reportedOutput,
        reportedCachedInput,
        reportedCachedInput,
        reportedCachedInput,
        state,
        DateTime.now().toUtc().toIso8601String(),
        id,
      ],
    );
  }

  Future<AiUsageTotals> usageTotals({
    int? bookId,
    AiUsageFilter filter = const AiUsageFilter(),
  }) async {
    final where = _UsageWhere(bookId, filter);
    final row = await customSelect(
      '''SELECT COUNT(*) attempts,
      COUNT(DISTINCT call_id) calls, COALESCE(SUM(reported_total),0) reported,
      COUNT(reported_total) known, SUM(CASE WHEN reported_total IS NULL THEN 1 ELSE 0 END) unknown,
      SUM(CASE WHEN reported_total IS NULL THEN ((input_bytes+output_bytes+5)/6+message_count*3) ELSE 0 END) estimate_min,
      SUM(CASE WHEN reported_total IS NULL THEN (input_bytes+output_bytes+message_count*16+32) ELSE 0 END) estimate_max,
      SUM(CASE WHEN state='running' THEN 1 ELSE 0 END) pending
      ,COALESCE(SUM(reported_input),0) input_tokens,
      COALESCE(SUM(reported_output),0) output_tokens,
      COUNT(reported_input) input_known,COUNT(reported_output) output_known
      ${where.from} WHERE ${where.sql}''',
      variables: where.variables,
    ).getSingle();
    return AiUsageTotals(
      calls: row.read<int>('calls'),
      attempts: row.read<int>('attempts'),
      reportedTokens: row.read<int>('reported'),
      reportedAttempts: row.read<int>('known'),
      unknownAttempts: row.readNullable<int>('unknown') ?? 0,
      estimatedTextMin: row.readNullable<int>('estimate_min') ?? 0,
      estimatedTextMax: row.readNullable<int>('estimate_max') ?? 0,
      pendingAttempts: row.readNullable<int>('pending') ?? 0,
      reportedInputTokens: row.read<int>('input_tokens'),
      reportedOutputTokens: row.read<int>('output_tokens'),
      inputReportedAttempts: row.read<int>('input_known'),
      outputReportedAttempts: row.read<int>('output_known'),
    );
  }

  /// Scan only priced rows with both provider counts, in bounded batches.
  /// Currency totals never convert currencies or use today's interface prices.
  Future<AiUsageCosts> usageCosts({
    int? bookId,
    AiUsageFilter filter = const AiUsageFilter(),
  }) async {
    final where = _UsageWhere(bookId, filter);
    final amounts = <String, (BigInt, BigInt, int)>{};
    var cursor = 0, attempts = 0;
    while (true) {
      final rows = await customSelect(
        '''SELECT u.id,u.model,u.pricing_json,
        u.reported_input,u.reported_output ${where.from}
        WHERE ${where.sql} AND u.id>? AND u.pricing_json IS NOT NULL
        AND u.reported_input IS NOT NULL AND u.reported_output IS NOT NULL
        AND (u.reported_total IS NULL OR u.reported_total=u.reported_input+u.reported_output)
        ORDER BY u.id LIMIT 128''',
        variables: [...where.variables, Variable(cursor)],
      ).get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        cursor = row.read<int>('id');
        final pricing = ApiPricing.fromJson(
          jsonDecode(row.read<String>('pricing_json')) as Map,
        );
        if (pricing.model != row.read<String>('model')) continue;
        final input = row.read<int>('reported_input'),
            output = row.read<int>('reported_output');
        final cost = pricing.estimate(
          inputLow: input,
          inputHigh: input,
          outputLow: output,
          outputHigh: output,
        );
        final old = amounts[pricing.currency] ?? (BigInt.zero, BigInt.zero, 0);
        amounts[pricing.currency] = (
          old.$1 + cost.lowMicro,
          old.$2 + cost.highMicro,
          old.$3 + 1,
        );
        attempts++;
      }
    }
    final currencies = amounts.keys.toList()..sort();
    return AiUsageCosts([
      for (final currency in currencies)
        AiCurrencyCost(
          ApproximateCost(
            currency,
            amounts[currency]!.$1,
            amounts[currency]!.$2,
          ),
          amounts[currency]!.$3,
        ),
    ], attempts);
  }

  Future<List<AiUsageAttempt>> usageAttempts({
    int? bookId,
    int? before,
    AiUsageFilter filter = const AiUsageFilter(),
  }) async {
    final where = _UsageWhere(bookId, filter, before: before);
    return [
      for (final row in await customSelect(
        '''SELECT u.*,COALESCE(b.title,'接口连接测试') book_title ${where.from} LEFT JOIN books b ON b.id=u.book_id
      WHERE ${where.sql} ORDER BY u.id DESC LIMIT 30''',
        variables: where.variables,
      ).get())
        AiUsageAttempt(row),
    ];
  }

  Future<List<({String id, String name})>> usageProfiles() async => [
    for (final row in await customSelect(
      '''SELECT profile_id,profile_name FROM ai_usage_attempts
      WHERE id IN (SELECT MAX(id) FROM ai_usage_attempts GROUP BY profile_id)
      ORDER BY id DESC LIMIT 200''',
    ).get())
      (
        id: row.read<String>('profile_id'),
        name: row.read<String>('profile_name'),
      ),
  ];

  Future<int> latestUsageId({
    required int bookId,
    bool includeBookVersions = false,
  }) async {
    final where = _UsageWhere(
      bookId,
      AiUsageFilter(includeBookVersions: includeBookVersions),
    );
    return (await customSelect(
      'SELECT COALESCE(MAX(u.id),0) last ${where.from} WHERE ${where.sql}',
      variables: where.variables,
    ).getSingle()).read<int>('last');
  }

  Future<void> recoverUsageAttempts() => customStatement(
    "UPDATE ai_usage_attempts SET state='interrupted',updated=? WHERE state='running'",
    [DateTime.now().toUtc().toIso8601String()],
  );
}
