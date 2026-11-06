import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart';

import '../ai/chat_client.dart';
import '../ai/fallback_request.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/task_routes.dart';
import '../ai/usage_tracked_request.dart';
import '../ai/work_coordinator.dart';
import '../analysis/source_packets.dart';
import '../analysis/estimate.dart' show TokenEstimate, estimateMessageTokens;
import '../core/material_evidence.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import 'structured_report.dart';
import 'coverage.dart';
import 'estimate.dart';

/// A stored report can be opened only after a separate, explicit spoiler choice.
/// This exception never permits generation or grants original-text read scope.
class ReportSpoilerRestriction extends StateError {
  ReportSpoilerRestriction(super.message);
}

class ReportController extends ChangeNotifier {
  ReportController(
    this.repository,
    this.vault, {
    required this.coordinator,
    required this.canUse,
    this.allowedRanges,
    this.scopeRevision,
    ChatRequest Function()? requestFactory,
  }) : _factory = requestFactory ?? ChatRequest.new {
    _cleanupSubscription = store.generatedRemovals.listen((removed) {
      if (_disposed ||
          !removed.any(
            (key) => key.$1 == 'report_version' || key.$1 == 'analysis_output',
          )) {
        return;
      }
      _permission = false;
      _request?.cancel();
      partial = '';
      notice = '部分报告或解析成果已手动清理；其余版本保留，请手动准备新报告';
      _changed();
    });
  }
  final AiRepository repository;
  final KeyVault vault;
  final AiWorkCoordinator coordinator;
  final Future<bool> Function(SourceSelection, CompanionSettings) canUse;
  final ReportAllowedRanges? allowedRanges;
  final Object? Function()? scopeRevision;
  Future<ReportCoveragePage> coverage(
    int bookId, {
    int page = 0,
    bool Function()? cancelled,
    void Function(int)? onProgress,
  }) => ReportCoverageReader(
    repository,
    material: material,
    canUse: canUse,
    allowedRanges: allowedRanges,
  ).page(bookId, page: page, cancelled: cancelled, onProgress: onProgress);
  final ChatRequest Function() _factory;

  /// Offline plan for the remaining report graph. Exact existing leaf/child
  /// payloads and every repeated prompt are measured; unfinished child text is
  /// unknown, so its bounded serialized representation contributes a range.
  Future<ReportEstimate> estimate(
    int reportId, {
    bool Function()? cancelled,
  }) async {
    void check() {
      if (cancelled?.call() == true || _disposed) throw StateError('报告估算已取消');
    }

    check();
    final report = await store.report(reportId);
    if (report == null) throw StateError('报告不存在');
    await validate(report);
    final settings = await repository.settings(report.bookId),
        profile = await repository.profileForTask(
          await repository.settings(report.bookId),
          AiTask.deepReport,
        );
    final settingsJson = jsonEncode(settings.toJson()),
        identity = jsonEncode(profile.requestIdentity());
    final prepared = CompanionSettings.decode(jsonEncode(report.settings));
    if (settings.promptForTask(AiTask.deepReport) !=
        prepared.promptForTask(AiTask.deepReport)) {
      throw StateError('报告提示词已变化，请手动重新准备');
    }
    final progress = await store.reportProgress(reportId);
    var after = 0, requests = 0, unknown = 0;
    var input = const TokenEstimate(0, 0);
    final limit = math.min(profile.maxTokens, 4096);
    while (true) {
      check();
      final rows = await store
          .customSelect(
            "SELECT * FROM report_nodes WHERE report_id=? AND status!='complete' AND id>? ORDER BY id LIMIT 20",
            variables: [Variable(reportId), Variable(after)],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        check();
        final node = ReportNode(row);
        after = node.id;
        final values = <Map<String, Object?>>[];
        var futureChildren = 0;
        if (node.level == 0) {
          values.addAll(await inputs(node));
        } else {
          final children = await store
              .customSelect(
                '''SELECT n.* FROM report_edges e JOIN report_nodes n ON n.id=e.child_id
            WHERE e.parent_id=? ORDER BY e.ordinal''',
                variables: [Variable(node.id)],
              )
              .get();
          for (final child in children) {
            final version = child.read<String>('status') == 'complete'
                ? await store.reportVersion(
                    child.read<int>('id'),
                    complete: true,
                  )
                : null;
            if (version == null) {
              futureChildren++;
              values.add({
                '编号': values.length + 1,
                '下层报告': child.read<int>('id'),
                'AI归纳': '',
                '分析要点': <Object>[],
              });
            } else {
              await store.requireGeneratedAvailable(
                'report_version',
                version.id,
              );
              final parsed = StructuredReport.parse(
                jsonEncode(version.parsed),
                4,
              );
              values.add({
                '编号': values.length + 1,
                '下层报告': child.read<int>('id'),
                'AI归纳': parsed.brief,
                '分析要点': [
                  for (final section in parsed.sections)
                    {
                      '栏目': section.heading,
                      '内容': section.body,
                      '推测': section.inferred,
                    },
                ],
              });
            }
          }
        }
        final measured = estimateMessageTokens(
          reportMessages(
            values,
            [
              settings.promptForTask(AiTask.deepReport),
              report.focus,
            ].where((s) => s.isNotEmpty).join('\n'),
            strict: settings.strict,
            aggregate: node.level > 0,
          ),
        );
        // Parsed child output is <=16000 UTF16 units. 6 bytes/unit covers JSON
        // escaping and UTF8; this intentionally broad future-text range is not
        // billed usage or a guarantee for an arbitrary model tokenizer.
        input += TokenEstimate(
          measured.low,
          measured.high + futureChildren * 96000,
        );
        unknown += futureChildren;
        requests++;
      }
    }
    check();
    await validate((await store.report(reportId))!);
    if (jsonEncode((await repository.settings(report.bookId)).toJson()) !=
            settingsJson ||
        jsonEncode(
              (await repository.profileForTask(
                await repository.settings(report.bookId),
                AiTask.deepReport,
              )).requestIdentity(),
            ) !=
            identity) {
      throw StateError('报告模型或设置在估算期间变化，请重新估算');
    }
    return ReportEstimate(
      requests: requests,
      nodes: progress.nodes,
      complete: progress.complete,
      unknownChildren: unknown,
      input: input,
      output: TokenEstimate(0, requests * limit),
      outputLimit: limit,
      profileId: profile.id,
      model: profile.model,
      pricing: profile.matchingPricing,
      created: DateTime.now().toUtc().toIso8601String(),
    );
  }

  ReaderStore get store => repository.store;
  bool busy = false, preparing = false, _permission = false, _disposed = false;
  int? activeId;
  int? preparingBookId;
  String notice = '', partial = '';
  UsageTrackedRequest? _request;
  Future<void>? _work;
  late final StreamSubscription<Set<(String, int)>> _cleanupSubscription;
  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void pause({bool immediately = false}) {
    _permission = false;
    if (immediately) _request?.cancel();
    notice = immediately ? '报告已请求暂停，部分输出保留' : '当前请求结束后暂停报告';
    _changed();
  }

  Future<void> waitForIdle() async {
    await _work;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_cleanupSubscription.cancel());
    _permission = false;
    _request?.cancel();
    super.dispose();
  }

  Future<MaterialEvidence> material(int outputId) async {
    await store.requireGeneratedAvailable('analysis_output', outputId);
    final row = await store
        .customSelect(
          '''SELECT o.id,o.source_json,o.summary,j.book_id,j.revision,j.status
      FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id
      JOIN analysis_jobs j ON j.id=s.job_id WHERE o.id=? AND o.status='complete' ''',
          variables: [Variable(outputId)],
        )
        .getSingleOrNull();
    if (row == null ||
        row.read<String>('status') == 'stale' ||
        (await store.analysisOptions(row.read<int>('book_id'))).revision !=
            row.read<int>('revision')) {
      throw StateError('解析资料已失效，请手动补充解析后重新准备报告');
    }
    final json =
        jsonDecode(row.read<String>('source_json')) as Map<String, dynamic>;
    final source = SourceSelection(
      json['bookId'] as int,
      json['start'] as int,
      json['end'] as int,
      json['text'] as String,
      hidden: [
        for (final r in json['hidden'] as List)
          SourceRange(r[0] as int, r[1] as int),
      ],
    );
    final facts = await store
        .customSelect(
          'SELECT * FROM analysis_facts WHERE output_id=? ORDER BY ordinal LIMIT 8',
          variables: [Variable(outputId)],
        )
        .get();
    final evidence = MaterialEvidence.checked(
      outputId,
      source,
      row.read<String>('summary'),
      [
        for (final f in facts)
          {
            'kind': f.read<String>('kind'),
            'name': f.read<String>('name'),
            'text': f.read<String>('body'),
            'quote': f.read<String>('quote'),
            'certainty': f.read<int>('inferred') == 1
                ? 'inference'
                : 'explicit',
          },
      ],
    );
    final canonical = await store.selection(
      source.bookId,
      source.start,
      source.end,
    );
    if (canonical.text != source.text ||
        canonical.displayText != source.displayText) {
      throw StateError('报告资料原文或过滤已变化');
    }
    return evidence;
  }

  Future<int> prepare(
    int bookId, {
    String focus = '情节、人物与关系',
    int tokenLimit = 0,
  }) async {
    if (busy || preparing) throw StateError('请先暂停报告任务');
    if (focus.trim().isEmpty ||
        focus.length > 4000 ||
        tokenLimit < 0 ||
        tokenLimit > 1000000000000) {
      throw ArgumentError('报告关注方向或本次上限无效');
    }
    preparing = true;
    preparingBookId = bookId;
    _permission = true;
    notice = '正在本地准备报告，不请求 AI';
    _changed();
    final work = _prepare(bookId, focus.trim(), tokenLimit);
    _work = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    try {
      return await work;
    } finally {
      preparing = false;
      preparingBookId = null;
      _permission = false;
      _changed();
    }
  }

  Future<int> _prepare(int bookId, String focus, int limit) async {
    final source = await AnalysisSources(store)
            .snapshot(bookId, AnalysisScan()),
        settings = await repository.settings(bookId);
    final now = DateTime.now().toUtc().toIso8601String();
    final id = await store.customInsert(
      '''INSERT INTO reports(book_id,revision,dependency,settings_json,focus,token_limit,after_usage,status,created,updated)
      VALUES(?,?,?,?,?,?,?,'preparing',?,?)''',
      variables: [
        Variable(bookId),
        Variable(source.revision),
        Variable(source.dependency),
        Variable(jsonEncode(settings.toJson())),
        Variable(focus),
        Variable(limit),
        Variable(await store.latestUsageId(bookId: bookId)),
        Variable(now),
        Variable(now),
      ],
    );
    activeId = id;
    try {
      var after = -1, ordinal = 0;
      final group = <int>[];
      while (true) {
        _check();
        final rows = await store
            .customSelect(
              '''SELECT o.id,s.start FROM analysis_outputs o
          JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id
          WHERE j.book_id=? AND j.revision=? AND j.status!='stale' AND o.status='complete' AND s.start>?
          AND NOT EXISTS(SELECT 1 FROM analysis_outputs newer JOIN analysis_segments ns ON ns.id=newer.segment_id
            JOIN analysis_jobs nj ON nj.id=ns.job_id WHERE newer.id>o.id AND newer.status='complete'
            AND nj.book_id=j.book_id AND nj.revision=j.revision AND nj.status!='stale' AND ns.start=s.start AND ns.end=s.end)
          ORDER BY s.start LIMIT 20''',
              variables: [
                Variable(bookId),
                Variable(source.revision),
                Variable(after),
              ],
            )
            .get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          _check();
          after = row.read<int>('start');
          final evidence = await material(row.read<int>('id'));
          if (settings.strict && !await canUse(evidence.source, settings)) {
            continue;
          }
          group.add(evidence.outputId);
          if (group.length == 4) {
            await store.appendReportNode(id, 0, ordinal++, outputs: group);
            group.clear();
          }
        }
        await Future<void>.delayed(Duration.zero);
      }
      if (group.isNotEmpty) {
        await store.appendReportNode(id, 0, ordinal++, outputs: group);
      }
      if (ordinal == 0) {
        throw StateError('当前允许范围内还没有可用解析资料；请查看“解析资料缺口”中的章节与原文范围，再决定是否手动解析');
      }
      var count = ordinal, level = 0;
      while (count > 1) {
        var cursor = -1, next = 0;
        while (true) {
          _check();
          final children = await store
              .customSelect(
                'SELECT id,ordinal FROM report_nodes WHERE report_id=? AND level=? AND ordinal>? ORDER BY ordinal LIMIT 4',
                variables: [Variable(id), Variable(level), Variable(cursor)],
              )
              .get();
          if (children.isEmpty) break;
          await store.appendReportNode(
            id,
            level + 1,
            next++,
            children: [for (final row in children) row.read<int>('id')],
          );
          cursor = children.last.read<int>('ordinal');
        }
        count = next;
        level++;
      }
      _check();
      await AnalysisSources(store).validate(source, AnalysisScan());
      await store.customStatement(
        "UPDATE reports SET prepared=1,status='paused',error='',updated=? WHERE id=?",
        [DateTime.now().toUtc().toIso8601String(), id],
      );
      notice = '准备完成，点击开始才会请求 AI；本报告仅使用已有有效资料。可在“解析资料缺口”查看尚未覆盖的章节与范围，不会自动补解析';
      return id;
    } catch (error) {
      await store.setReportStatus(id, 'failed', error: _error(error));
      rethrow;
    }
  }

  void _check() {
    if (!_permission || _disposed) throw StateError('报告已暂停，请手动继续');
  }

  String _error(Object error) {
    final value = '$error';
    return value.substring(0, math.min(value.length, 2000));
  }

  /// Read source IDs in bounded batches, including the full transitive closure
  /// of summaries. No inherited fact can escape today's scope/filter checks.
  Future<void> validate(StoredReport report, {int? nodeId}) =>
      _validate(report, nodeId: nodeId, spoilersAcknowledged: false);

  /// Local viewing/export only. Generation always calls [validate] above.
  Future<void> validateForReading(
    StoredReport report, {
    required bool spoilersAcknowledged,
    int? nodeId,
  }) => _validate(
    report,
    nodeId: nodeId,
    spoilersAcknowledged: spoilersAcknowledged,
    localReading: true,
  );

  /// Structural validity does not grant permission to display any node.
  Future<void> validateReadingStructure(StoredReport report) async {
    final fresh = await store.report(report.id);
    if (fresh == null ||
        fresh.bookId != report.bookId ||
        fresh.status == 'stale' ||
        !fresh.prepared ||
        report.status == 'stale' ||
        !report.prepared) {
      throw StateError('报告未准备完成或已失效');
    }
    final snapshot = await AnalysisSources(store)
        .snapshot(report.bookId, AnalysisScan());
    if (snapshot.dependency != report.dependency) {
      throw StateError('报告原文或过滤已变化');
    }
    final invalid = await store
        .customSelect(
          '''SELECT 1 FROM report_edges e
      JOIN report_nodes parent ON parent.id=e.parent_id JOIN report_nodes child ON child.id=e.child_id
      WHERE parent.report_id=? AND (child.report_id!=parent.report_id OR child.level+1!=parent.level) LIMIT 1''',
          variables: [Variable(report.id)],
        )
        .getSingleOrNull();
    if (invalid != null) throw StateError('报告资料层级无效，请重新准备');
  }

  /// One bounded UI page shares the expensive chapter/dependency scan. Source
  /// closure and current scope still apply separately to every returned node.
  Future<Set<int>> readableNodes(
    StoredReport report,
    List<int> ids, {
    required bool spoilersAcknowledged,
  }) async {
    if (ids.length > 20 || ids.toSet().length != ids.length) {
      throw ArgumentError('一次最多检查 20 个不同报告分节');
    }
    await validateReadingStructure(report);
    final allowed = <int>{};
    for (final id in ids) {
      try {
        await _validate(
          report,
          nodeId: id,
          spoilersAcknowledged: spoilersAcknowledged,
          localReading: true,
          structureChecked: true,
        );
        allowed.add(id);
      } on ReportSpoilerRestriction {
        // A hidden node is omitted completely, including its ancestors' text.
      }
    }
    await validateReadingStructure((await store.report(report.id))!);
    return allowed;
  }

  Future<void> _validate(
    StoredReport report, {
    int? nodeId,
    required bool spoilersAcknowledged,
    bool localReading = false,
    bool structureChecked = false,
  }) async {
    if (!structureChecked) await validateReadingStructure(report);
    if (nodeId != null &&
        (await store
                .customSelect(
                  'SELECT 1 FROM report_nodes WHERE id=? AND report_id=?',
                  variables: [Variable(nodeId), Variable(report.id)],
                )
                .getSingleOrNull()) ==
            null) {
      throw StateError('报告分节不存在或不属于本报告');
    }
    final current = await repository.settings(report.bookId),
        original = CompanionSettings.decode(jsonEncode(report.settings));
    if (!spoilersAcknowledged &&
        current.strict &&
        !original.strict &&
        !(localReading && nodeId != null)) {
      throw ReportSpoilerRestriction('此报告含非严格模式资料，当前严格模式下不可使用或导出');
    }
    var after = 0;
    while (true) {
      final rows = await store
          .customSelect(
            '''${nodeId == null ? '' : '''WITH RECURSIVE descendants(id) AS (
        SELECT ? UNION SELECT e.child_id FROM report_edges e JOIN descendants d ON d.id=e.parent_id)'''}
        SELECT i.output_id FROM report_inputs i JOIN report_nodes n ON n.id=i.node_id
        WHERE n.report_id=? ${nodeId == null ? '' : 'AND i.node_id IN (SELECT id FROM descendants)'}
        AND i.output_id>? GROUP BY i.output_id ORDER BY i.output_id LIMIT 32''',
            variables: [
              if (nodeId != null) Variable(nodeId),
              Variable(report.id),
              Variable(after),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        final evidence = await material(row.read<int>('output_id'));
        if (evidence.source.bookId != report.bookId) {
          throw StateError('报告资料不属于本书');
        }
        if (!spoilersAcknowledged &&
            current.strict &&
            !await canUse(evidence.source, current)) {
          throw ReportSpoilerRestriction('严格防剧透：报告含当前允许范围外的资料，请回到对应已读位置后再使用');
        }
        after = evidence.outputId;
      }
    }
  }

  Future<void> start(int reportId) async {
    if (busy || preparing) throw StateError('请先暂停当前报告');
    busy = true;
    _permission = true;
    activeId = reportId;
    partial = '';
    _changed();
    final work = _run(reportId);
    _work = work;
    try {
      await work;
    } finally {
      busy = false;
      _permission = false;
      _request = null;
      _changed();
    }
  }

  Future<void> _run(int id) async {
    try {
      var report = await store.report(id);
      if (report == null) throw StateError('报告不存在');
      await validate(report);
      await store.setReportStatus(id, 'running');
      while (_permission && !_disposed) {
        report = (await store.report(id))!;
        final node = await store.nextReportNode(id);
        if (node == null) {
          await store.setReportStatus(id, 'complete');
          notice = '深度报告已完成';
          return;
        }
        await _runNode(report, node);
      }
      await store.setReportStatus(id, 'paused');
    } catch (error) {
      final fresh = await store.report(id);
      if (fresh != null && fresh.status != 'stale') {
        await store.setReportStatus(id, 'paused', error: _error(error));
      }
      notice = _error(error);
    }
  }

  Future<List<Map<String, Object?>>> inputs(ReportNode node) async {
    if (node.level == 0) {
      final rows = await store
          .customSelect(
            'SELECT output_id FROM report_inputs WHERE node_id=? ORDER BY ordinal',
            variables: [Variable(node.id)],
          )
          .get();
      final result = <Map<String, Object?>>[];
      for (final row in rows) {
        final m = await material(row.read<int>('output_id'));
        result.add({
          '编号': result.length + 1,
          '资料版本': m.outputId,
          '出处': '[${m.source.start},${m.source.end})',
          '原文': m.source.displayText,
          'AI摘要': m.summary,
          'AI资料': m.facts,
        });
      }
      return result;
    }
    final rows = await store
        .customSelect(
          'SELECT child_id FROM report_edges WHERE parent_id=? ORDER BY ordinal',
          variables: [Variable(node.id)],
        )
        .get();
    final result = <Map<String, Object?>>[];
    for (final row in rows) {
      final child = row.read<int>('child_id'),
          version = await store.reportVersion(child, complete: true);
      if (version == null) throw StateError('下层报告尚未完成');
      final parsed = StructuredReport.parse(jsonEncode(version.parsed), 4);
      result.add({
        '编号': result.length + 1,
        '下层报告': child,
        'AI归纳': parsed.brief,
        '分析要点': [
          for (final section in parsed.sections)
            {'栏目': section.heading, '内容': section.body, '推测': section.inferred},
        ],
      });
    }
    return result;
  }

  Future<void> _runNode(StoredReport report, ReportNode node) async {
    _check();
    await validate(report, nodeId: node.id);
    final settings = await repository.settings(report.bookId),
        original = await repository.profileForTask(
          await repository.settings(report.bookId),
          AiTask.deepReport,
        );
    final preparedSettings = CompanionSettings.decode(
      jsonEncode(report.settings),
    );
    if (settings.promptForTask(AiTask.deepReport) !=
        preparedSettings.promptForTask(AiTask.deepReport)) {
      throw StateError('报告提示词已变化，请手动重新准备；旧报告和版本保留');
    }
    final profile = ApiProfile.fromJson({
      ...original.toJson(),
      'maxTokens': math.min(original.maxTokens, 4096),
    });
    final credential = await captureCredential(
      vault,
      profile.credentialStorageId,
    );
    final key = credential.key;
    if (key == null || key.trim().isEmpty) throw StateError('请先保存报告 API 的密钥');
    final evidence = await inputs(node);
    final messages = reportMessages(
      evidence,
      [
        settings.promptForTask(AiTask.deepReport),
        report.focus,
      ].where((s) => s.isNotEmpty).join('\n'),
      strict: settings.strict,
      aggregate: node.level > 0,
    );
    final now = DateTime.now().toUtc().toIso8601String();
    final version = await store.customInsert(
      "INSERT INTO report_versions(node_id,status,profile_json,created,updated) VALUES(?,'running',?,?,?)",
      variables: [
        Variable(node.id),
        Variable(jsonEncode(profile.toJson())),
        Variable(now),
        Variable(now),
      ],
    );
    await store.customStatement(
      "UPDATE report_nodes SET status='running' WHERE id=?",
      [node.id],
    );
    final request = _request = UsageTrackedRequest(
      withBookFallback(
        _factory(),
        createRequest: _factory,
        repository: repository,
        vault: vault,
        bookId: report.bookId,
        settings: settings,
      ),
      store: store,
      bookId: report.bookId,
      task: AiTask.deepReport,
      coordinator: coordinator,
      background: true,
      reportId: report.id,
      authorizeAttempt: () async {
        final fresh = (await store.report(report.id))!;
        if (fresh.tokenLimit > 0) {
          final usage = await store.usageTotals(
            bookId: report.bookId,
            filter: AiUsageFilter(reportId: report.id),
          );
          if (usage.reportedTokens + usage.estimatedTextMax >=
              fresh.tokenLimit) {
            throw StateError('本次报告 token 上限已达到，请调整后手动继续');
          }
        }
      },
      onNotice: (value) {
        notice = value;
        _changed();
      },
    );
    request.beforeDispatch = () async {
      final dispatchRevision = repository.dispatchRevision(report.bookId);
      final scope = scopeRevision?.call();
      _check();
      await store.requireAiOriginalAllowed(report.bookId);
      await validate((await store.report(report.id))!, nodeId: node.id);
      final latest = await repository.settings(report.bookId),
          route = await repository.profileForTask(
            await repository.settings(report.bookId),
            AiTask.deepReport,
          );
      if (jsonEncode(route.requestIdentity()) !=
              jsonEncode(original.requestIdentity()) ||
          latest.strict != settings.strict ||
          latest.promptForTask(AiTask.deepReport) !=
              settings.promptForTask(AiTask.deepReport) ||
          latest.historicalRead != settings.historicalRead) {
        throw StateError('模型、提示词或防剧透设置已变化，请手动重试');
      }
      await credential.requireCurrent();
      if (dispatchRevision != repository.dispatchRevision(report.bookId)) {
        throw StateError('报告接口或设置在发送核验期间变化，请手动重试；未发送请求');
      }
      if (scopeRevision != null && scope != scopeRevision!.call()) {
        throw StateError('阅读允许范围在发送核验期间变化，请手动重试；未发送请求');
      }
      _check();
    };
    partial = '';
    int? usage;
    String? finish;
    var checkpoint = DateTime.now();
    var activeProfile = profile;
    try {
      await for (final event in request.stream(profile, key, messages)) {
        if (event.profile != null && !identical(event.profile, activeProfile)) {
          activeProfile = event.profile!;
          await store.customStatement(
            "UPDATE report_versions SET profile_json=? WHERE id=? AND status='running'",
            [jsonEncode(activeProfile.toJson()), version],
          );
        }
        if (partial.length + event.text.length > 12000) {
          throw const FormatException('报告输出过长，部分版本保留');
        }
        partial += event.text;
        usage = event.usage ?? usage;
        finish = event.finish ?? finish;
        if (DateTime.now().difference(checkpoint).inMilliseconds >= 500) {
          await store.customStatement(
            'UPDATE report_versions SET content=?,usage=?,updated=? WHERE id=?',
            [partial, usage, DateTime.now().toUtc().toIso8601String(), version],
          );
          checkpoint = DateTime.now();
          _changed();
        }
      }
      if (request.cancelled || finish != 'stop') {
        throw StateError(request.cancelled ? '报告已暂停' : '报告未完整结束，请手动重试');
      }
      final parsed = StructuredReport.parse(partial, evidence.length);
      await validate((await store.report(report.id))!, nodeId: node.id);
      await store.transaction(() async {
        await store.customStatement(
          "UPDATE report_versions SET content=?,parsed_json=?,status='complete',usage=?,updated=? WHERE id=?",
          [
            partial,
            jsonEncode(parsed.toJson()),
            usage,
            DateTime.now().toUtc().toIso8601String(),
            version,
          ],
        );
        await store.customStatement(
          "UPDATE report_nodes SET status='complete' WHERE id=?",
          [node.id],
        );
      });
      notice = '已完成报告层 ${node.level + 1} · 第 ${node.ordinal + 1} 节';
    } catch (error) {
      await store.customStatement(
        'UPDATE report_versions SET content=?,status=?,error=?,usage=?,updated=? WHERE id=?',
        [
          partial,
          request.cancelled ? 'paused' : 'failed',
          _error(error),
          usage,
          DateTime.now().toUtc().toIso8601String(),
          version,
        ],
      );
      await store.customStatement(
        "UPDATE report_nodes SET status='failed' WHERE id=?",
        [node.id],
      );
      rethrow;
    } finally {
      request.cancel();
      _request = null;
      _changed();
    }
  }
}
