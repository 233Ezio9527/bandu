import 'dart:convert';

import 'package:drift/drift.dart';

import '../core/text_blocks.dart';
import '../core/material_evidence.dart';
import '../data/reader_store.dart';
import 'models.dart';
import 'task_routes.dart';
import 'task_prompts.dart';

class _DispatchRevisions {
  int pool = 0;
  final books = <int, int>{};
}

class AiRepository {
  AiRepository(this.store);
  final ReaderStore store;
  static final _revisions = Expando<_DispatchRevisions>();
  _DispatchRevisions get _revision =>
      _revisions[store] ??= _DispatchRevisions();
  ({int pool, int book}) dispatchRevision(int bookId) =>
      (pool: _revision.pool, book: _revision.books[bookId] ?? 0);

  Future<ApiProfile> profileForTask(
    CompanionSettings settings,
    AiTask task,
  ) async {
    final route = settings.taskRoutes[task] ?? const AiTaskRoute();
    route.validate();
    final parent = task == AiTask.ideaSummary
        ? AiTask.analysis
        : task == AiTask.ideaDiscussion
        ? AiTask.wholeBookChat
        : null;
    final inherited = parent == null
        ? const AiTaskRoute()
        : settings.taskRoutes[parent] ?? const AiTaskRoute();
    inherited.validate();
    final id = route.profileId ?? inherited.profileId ?? settings.profileId;
    final profile = (await profiles()).where((p) => p.id == id).firstOrNull;
    if (profile == null) {
      if (route.profileId != null || inherited.profileId != null) {
        throw StateError('${task.label}指定的接口已移除，请重新选择');
      }
      throw StateError('请在本书伴读设置中选择 API');
    }
    final result = ApiProfile(
      id: profile.id,
      credentialRef: profile.credentialRef,
      name: profile.name,
      baseUrl: profile.baseUrl,
      model: route.model.trim().isNotEmpty
          ? route.model.trim()
          : route.profileId == null && inherited.model.trim().isNotEmpty
          ? inherited.model.trim()
          : profile.model,
      isDefault: profile.isDefault,
      timeoutSeconds: profile.timeoutSeconds,
      retries: profile.retries,
      maxTokens: profile.maxTokens,
      requestUsage: profile.requestUsage,
      pricing: profile.pricing,
    );
    result.validate();
    return result;
  }

  Future<List<ApiProfile>> profiles() async =>
      (await store
              .customSelect('SELECT config FROM api_profiles ORDER BY id')
              .get())
          .map(
            (r) => ApiProfile.fromJson(
              jsonDecode(r.read<String>('config')) as Map<String, dynamic>,
            ),
          )
          .toList();

  Future<void> saveProfile(ApiProfile profile) async {
    profile.validate();
    _revision.pool++;
    await store.transaction(() => _writeProfile(profile));
  }

  /// Compare the editor's original snapshot under the same write transaction
  /// that publishes its complete endpoint/credential pairing.
  /// Recheck cancellation after queued or awaited work, before committing.
  Future<void> saveProfileIfCurrent(
    ApiProfile profile, {
    required ApiProfile? expected,
    void Function()? checkAllowed,
  }) async {
    profile.validate();
    _revision.pool++;
    await store.transaction(() async {
      checkAllowed?.call();
      await _requireProfileSnapshot(profile.id, expected);
      checkAllowed?.call();
      await _writeProfile(profile);
      checkAllowed?.call();
    });
  }

  Future<void> _requireProfileSnapshot(String id, ApiProfile? expected) async {
    final current = (await profiles()).where((p) => p.id == id).firstOrNull;
    if ((expected != null && expected.id != id) ||
        jsonEncode(current?.toJson()) != jsonEncode(expected?.toJson())) {
      throw StateError('接口已在其他页面变化，请重新打开后保存');
    }
  }

  Future<void> _writeProfile(ApiProfile profile) async {
    if (profile.isDefault) {
      for (final old in await profiles()) {
        final j = old.toJson()..['isDefault'] = false;
        await store.customStatement(
          'UPDATE api_profiles SET config=? WHERE id=?',
          [jsonEncode(j), old.id],
        );
      }
    }
    await store.customStatement(
      'INSERT OR REPLACE INTO api_profiles VALUES(?,?)',
      [profile.id, jsonEncode(profile.toJson())],
    );
  }

  Future<void> deleteProfileIfCurrent(ApiProfile expected) async {
    _revision.pool++;
    await store.transaction(() async {
      await _requireProfileSnapshot(expected.id, expected);
      await store.customStatement('DELETE FROM api_profiles WHERE id=?', [
        expected.id,
      ]);
    });
  }

  Future<void> deleteProfile(String id) {
    _revision.pool++;
    return store.customStatement('DELETE FROM api_profiles WHERE id=?', [id]);
  }

  /// Resolve the default once per book; later default changes affect new books.
  Future<CompanionSettings> settings(int bookId) async {
    final row = await store
        .customSelect(
          'SELECT config FROM companion_settings WHERE book_id=?',
          variables: [Variable(bookId)],
        )
        .getSingleOrNull();
    if (row != null) {
      final raw = row.read<String>('config');
      final value = CompanionSettings.decode(raw);
      final metadata = jsonDecode(raw) as Map;
      if (value.profileId == null && metadata['deferDefaultProfile'] == true) {
        return store.transaction(() async {
          // A settings page or another reader may have saved after the first
          // read. Resolve only the current pending preference row under the
          // write transaction, so an explicit choice cannot be overwritten.
          final current = await store
              .customSelect(
                'SELECT config FROM companion_settings WHERE book_id=?',
                variables: [Variable(bookId)],
              )
              .getSingleOrNull();
          if (current == null) return settings(bookId);
          final raw = current.read<String>('config');
          final value = CompanionSettings.decode(raw);
          if (value.profileId == null &&
              (jsonDecode(raw) as Map)['deferDefaultProfile'] == true) {
            final pool = await profiles();
            final selected =
                pool.where((p) => p.isDefault).firstOrNull ?? pool.firstOrNull;
            if (selected != null) {
              final assigned = value.toJson()..['profileId'] = selected.id;
              final bound = CompanionSettings.decode(jsonEncode(assigned));
              await saveSettings(bookId, bound);
              return bound;
            }
          }
          return value;
        });
      }
      return value;
    }
    final pool = await profiles();
    final defaults = pool.where((p) => p.isDefault);
    final value = CompanionSettings(
      profileId: defaults.isNotEmpty ? defaults.first.id : pool.firstOrNull?.id,
    );
    return store.transaction(() async {
      // Default discovery can await while another settings page saves. Install
      // the initial value only if the row is still absent under the write
      // transaction; even an explicitly unbound row must win unchanged.
      final current = await store
          .customSelect(
            'SELECT config FROM companion_settings WHERE book_id=?',
            variables: [Variable(bookId)],
          )
          .getSingleOrNull();
      if (current != null) return settings(bookId);
      // No profile yet: defer assignment until the first one is created.
      if (value.profileId != null) await saveSettings(bookId, value);
      return value;
    });
  }

  Future<void> saveSettings(
    int bookId,
    CompanionSettings settings, {
    bool deferDefaultProfile = false,
  }) async {
    final backup = settings.fallbackProfileId;
    if (backup != null && (backup.trim().isEmpty || backup.length > 128)) {
      throw ArgumentError('备用接口标识无效');
    }
    validateTaskPrompts(settings.taskPrompts);
    if (!CompanionSettings.ideaModes.contains(settings.ideaMode)) {
      throw ArgumentError('灵感讨论倾向无效');
    }
    settings.quota.validate();
    for (final route in settings.taskRoutes.values) {
      route.validate();
    }
    _revision.books[bookId] = (_revision.books[bookId] ?? 0) + 1;
    await store.customStatement(
      'INSERT OR REPLACE INTO companion_settings VALUES(?,?)',
      [
        bookId,
        jsonEncode({
          ...settings.toJson(),
          if (deferDefaultProfile && settings.profileId == null)
            'deferDefaultProfile': true,
        }),
      ],
    );
  }

  Future<void> recoverInterrupted() => store.transaction(() async {
    await store.customStatement(
      "UPDATE ai_explanations SET status='paused',error='上次任务已中断，请手动重试；旧输出保留' WHERE status IN ('running','queued')",
    );
    await store.recoverUsageAttempts();
    await store.recoverAnalysisTasks();
    await store.recoverReports();
  });

  Future<AiExplanation> create(
    SourceSelection source,
    ApiProfile profile,
    CompanionSettings settings, {
    int? parentId,
    int? replyTo,
    String question = '',
    String status = 'running',
    bool wholeBookChat = false,
  }) async {
    final canonical = await store.selection(
      source.bookId,
      source.start,
      source.end,
    );
    if (canonical.text != source.text || canonical.displayText.trim().isEmpty) {
      throw StateError('选文已变化或为空，请重新选择');
    }
    source = canonical;
    final filterVersion = (await store.filterPolicy(source.bookId)).version;
    int? topic;
    if (parentId != null) {
      final previous = await byId(parentId);
      if (previous == null || !sameSource(previous.source, source)) {
        throw StateError('重新生成的来源不匹配');
      }
      topic = previous.topic;
      replyTo = previous.replyTo;
      question = previous.question;
      wholeBookChat = previous.wholeBookChat;
    } else if (replyTo != null) {
      final anchor = await byId(replyTo);
      if (anchor == null || !sameSource(anchor.source, source)) {
        throw StateError('追问的来源不匹配');
      }
      topic = anchor.topic;
      wholeBookChat = anchor.wholeBookChat;
      if (question.trim().isEmpty || question.length > 2000) {
        throw StateError('请输入不超过 2000 字符的追问');
      }
    }
    final created = DateTime.now();
    final id = await store.customInsert(
      '''INSERT INTO ai_explanations
      (book_id,start,end,source,profile,settings,created,parent_id,topic_id,reply_to,question,status,context)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)''',
      variables: [
        Variable(source.bookId),
        Variable(source.start),
        Variable(source.end),
        Variable(source.text),
        Variable(jsonEncode(profile.toJson())),
        Variable(jsonEncode(settings.toJson())),
        Variable(created.toIso8601String()),
        Variable(parentId),
        Variable(topic),
        Variable(replyTo),
        Variable(question.trim()),
        Variable(status),
        Variable(
          jsonEncode({
            'filterVersion': filterVersion,
            'wholeBookChat': wholeBookChat,
          }),
        ),
      ],
    );
    topic ??= id;
    await store.customStatement(
      'UPDATE ai_explanations SET topic_id=? WHERE id=?',
      [topic, id],
    );
    return AiExplanation(
      id: id,
      source: source,
      profile: profile,
      settings: settings,
      created: created,
      parentId: parentId,
      topicId: topic,
      replyTo: replyTo,
      question: question.trim(),
      status: status,
      filterVersion: filterVersion,
      wholeBookChat: wholeBookChat,
    );
  }

  Future<void> save(AiExplanation value) => store.customStatement(
    '''UPDATE ai_explanations
    SET content=?,status=?,error=?,usage=?,attempts=?,profile=?,settings=?,context=? WHERE id=?''',
    [
      value.content,
      value.status,
      value.error,
      value.usage,
      value.attempts,
      jsonEncode(value.profile.toJson()),
      jsonEncode(value.settings.toJson()),
      jsonEncode({
        'filterVersion': value.filterVersion,
        'wholeBookChat': value.wholeBookChat,
        'ids': value.contextIds,
        'truncated': value.contextTruncated,
        'recallSources': [
          for (final s in value.recallSources)
            {'b': s.bookId, 'a': s.start, 'z': s.end, 't': s.text},
        ],
        'recallQuery': value.recallQuery,
        'recallSearched': value.recallSearched,
        'materials': [
          for (final material in value.materials)
            material.toJson(value.recallSources),
        ],
      }),
      value.id,
    ],
  );

  Future<AiExplanation?> byId(int id) async {
    final row = await store
        .customSelect(
          'SELECT * FROM ai_explanations WHERE id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    return row == null ? null : _project(_decode(row));
  }

  Future<String> draft(int topic) async =>
      (await store
              .customSelect(
                'SELECT body FROM ai_drafts WHERE topic_id=?',
                variables: [Variable(topic)],
              )
              .getSingleOrNull())
          ?.read<String>('body') ??
      '';
  Future<void> saveDraft(int topic, String text) => store.customStatement(
    'INSERT OR REPLACE INTO ai_drafts VALUES(?,?)',
    [topic, text],
  );

  Future<List<AiExplanation>> branch(AiExplanation anchor) async {
    final result = <AiExplanation>[];
    final seen = <int>{};
    AiExplanation? node = await byId(anchor.id);
    while (node != null && result.length < 12 && seen.add(node.id)) {
      if (!sameSource(node.source, anchor.source) ||
          node.topic != anchor.topic) {
        break;
      }
      result.add(node);
      node = node.replyTo == null ? null : await byId(node.replyTo!);
    }
    return result.reversed.toList();
  }

  /// Counts genuinely new canonical source units without loading historical
  /// source or output bodies. Successful ranges survive app restarts, setting
  /// changes and manual payload cleanup; unsuccessful attempts grant no credit.
  Future<int> unexplainedUnits(int bookId, int start, int end) async {
    if (bookId < 1 || start < 0 || end <= start) {
      throw ArgumentError('自动伴读原文范围无效');
    }
    final row = await store
        .customSelect(
          '''WITH overlaps AS (
        SELECT MAX(start,?) AS a,MIN(end,?) AS z FROM ai_explanations
        WHERE book_id=? AND start<? AND end>?
        AND status IN ('complete','limited') AND reply_to IS NULL
        AND question='' AND COALESCE(json_extract(context,'\$.wholeBookChat'),0)=0
      ), ordered AS (
        SELECT a,z,MAX(z) OVER (
          ORDER BY a,z ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ) AS previous_end FROM overlaps
      ) SELECT COALESCE(SUM(MAX(0,z-MAX(a,COALESCE(previous_end,a)))),0)
        AS covered FROM ordered''',
          variables: [
            Variable(start),
            Variable(end),
            Variable(bookId),
            Variable(end),
            Variable(start),
          ],
        )
        .getSingle();
    return (end - start - row.read<int>('covered')).clamp(0, end - start);
  }

  Future<List<AiExplanation>> history(
    int bookId, {
    int? before,
    int? topic,
    bool? wholeBookChat,
  }) async {
    final rows = await store
        .customSelect(
          '''SELECT * FROM ai_explanations WHERE book_id=?
      ${before == null ? '' : 'AND id<?'} ${topic == null ? '' : 'AND topic_id=?'}
      ${wholeBookChat == null ? '' : "AND COALESCE(json_extract(context,'\$.wholeBookChat'),0)=?"}
      ORDER BY id DESC LIMIT 20''',
          variables: [
            Variable(bookId),
            if (before != null) Variable(before),
            if (topic != null) Variable(topic),
            if (wholeBookChat != null) Variable(wholeBookChat ? 1 : 0),
          ],
        )
        .get();
    final result = <AiExplanation>[];
    final active = (await store.filterPolicy(bookId)).active;
    for (final row in rows) {
      result.add(active ? await _project(_decode(row)) : _decode(row));
    }
    return result;
  }

  Future<AiExplanation> _project(AiExplanation value) async {
    if (!(await store.filterPolicy(value.source.bookId)).active) {
      return value;
    }
    return value.update(
      source: await store.projectSource(value.source),
      recallSources: [
        for (final ref in value.recallSources) await store.projectSource(ref),
      ],
    );
  }

  AiExplanation _decode(QueryRow r) {
    final context =
        jsonDecode(r.read<String>('context')) as Map<String, dynamic>;
    return AiExplanation(
      id: r.read<int>('id'),
      source: SourceSelection(
        r.read<int>('book_id'),
        r.read<int>('start'),
        r.read<int>('end'),
        r.read<String>('source'),
      ),
      profile: ApiProfile.fromJson(
        jsonDecode(r.read<String>('profile')) as Map<String, dynamic>,
      ),
      settings: CompanionSettings.decode(r.read<String>('settings')),
      created: DateTime.parse(r.read<String>('created')),
      parentId: r.readNullable<int>('parent_id'),
      content: r.read<String>('content'),
      status: r.read<String>('status'),
      error: r.read<String>('error'),
      usage: r.readNullable<int>('usage'),
      attempts: r.read<int>('attempts'),
      topicId: r.readNullable<int>('topic_id'),
      replyTo: r.readNullable<int>('reply_to'),
      question: r.read<String>('question'),
      contextIds: (context['ids'] as List? ?? const []).cast<int>(),
      contextTruncated: context['truncated'] as bool? ?? false,
      recallSources: _recallSources(context),
      materials: _materials(context),
      recallQuery: context['recallQuery'] as String? ?? '',
      recallSearched: context['recallSearched'] as bool? ?? false,
      filterVersion: context['filterVersion'] as String? ?? '',
      wholeBookChat: context['wholeBookChat'] as bool? ?? false,
    );
  }

  List<SourceSelection> _recallSources(Map<String, dynamic> context) => [
    for (final raw in context['recallSources'] as List? ?? const [])
      SourceSelection(
        (raw as Map)['b'] as int,
        raw['a'] as int,
        raw['z'] as int,
        raw['t'] as String,
      ),
  ];

  List<MaterialEvidence> _materials(Map<String, dynamic> context) {
    final raw = context['materials'];
    if (raw == null) return const [];
    if (raw is! List || raw.length > 2) throw const FormatException('解析资料快照超限');
    final sources = _recallSources(context);
    return [
      for (final item in raw) MaterialEvidence.fromJson(item as Map, sources),
    ];
  }

  /// An old answer can contain facts inherited through older requests even when
  /// those requests fall outside today's 12-message display/context window.
  /// Read metadata only and walk the actual sent-context graph before using it.
  Future<List<SourceSelection>> provenanceFor(
    AiExplanation anchor, {
    bool requireStrict = true,
  }) async {
    final waiting = <int>[anchor.id], seen = <int>{};
    final evidence = <String, SourceSelection>{};
    while (waiting.isNotEmpty) {
      final id = waiting.removeLast();
      if (!seen.add(id)) continue;
      if (seen.length > 256) throw StateError('此分支的历史依据较多，请从当前片段新建话题');
      final row = await store
          .customSelect(
            '''SELECT id,book_id,start,end,source,settings,topic_id,context
        FROM ai_explanations WHERE id=?''',
            variables: [Variable(id)],
          )
          .getSingleOrNull();
      if (row == null ||
          row.read<int>('book_id') != anchor.source.bookId ||
          row.read<int>('start') != anchor.source.start ||
          row.read<int>('end') != anchor.source.end ||
          row.read<String>('source') != anchor.source.text ||
          (row.readNullable<int>('topic_id') ?? id) != anchor.topic) {
        throw StateError('历史依据记录缺失或来源不一致，未发送此分支');
      }
      if (requireStrict &&
          !CompanionSettings.decode(row.read<String>('settings')).strict) {
        throw StateError('此分支含非严格模式历史，请从当前片段新建话题');
      }
      final context =
          jsonDecode(row.read<String>('context')) as Map<String, dynamic>;
      final refs = _recallSources(context);
      if (refs.length > 4) throw StateError('历史资料记录异常');
      for (final s in refs) {
        if (s.bookId != anchor.source.bookId ||
            s.text.length > 2048 ||
            s.end - s.start != s.text.length) {
          throw StateError('历史资料来源异常');
        }
        evidence['${s.bookId}:${s.start}:${s.end}'] = s;
      }
      if (evidence.length > 192) throw StateError('历史引用较多，请从当前片段新建话题');
      for (final dependency
          in (context['ids'] as List? ?? const []).cast<int>()) {
        if (dependency >= id || dependency <= 0) throw StateError('历史依赖关系异常');
        if (!seen.contains(dependency)) waiting.add(dependency);
      }
    }
    return evidence.values.toList();
  }

  /// Audit actual sent dependencies, not regeneration parent links. Old output
  /// remains readable, but cannot silently reintroduce newly hidden source.
  Future<void> validateFilteredHistory(AiExplanation anchor) async {
    await store.requireSourceAvailable(anchor.source.bookId);
    final policy = await store.filterPolicy(anchor.source.bookId);
    final pending = <int>[anchor.id], seen = <int>{};
    final checkedSources = <int>{anchor.source.bookId};
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (!seen.add(id)) continue;
      if (seen.length > 256) throw StateError('历史依据较多，请重新生成解释后继续');
      final row = await store
          .customSelect(
            'SELECT book_id,start,end,context FROM ai_explanations WHERE id=?',
            variables: [Variable(id)],
          )
          .getSingleOrNull();
      if (row == null || row.read<int>('book_id') != anchor.source.bookId) {
        throw StateError('历史依据缺失');
      }
      final context =
          jsonDecode(row.read<String>('context')) as Map<String, dynamic>;
      final references = _recallSources(context);
      for (final ref in references) {
        if (checkedSources.add(ref.bookId)) {
          await store.requireSourceAvailable(ref.bookId);
        }
      }
      if (policy.active &&
          (context['filterVersion'] as String? ?? '') != policy.version) {
        final source = await store.selection(
          anchor.source.bookId,
          row.read<int>('start'),
          row.read<int>('end'),
        );
        if (source.hidden.isNotEmpty) {
          throw StateError('过滤规则已变化，此分支含已隐藏的原文；请重新生成解释后继续，旧解释保留');
        }
        for (final ref in references) {
          if ((await store.filterRanges(
            ref.bookId,
            ref.start,
            ref.end,
          )).isNotEmpty) {
            throw StateError('过滤规则已变化，历史回顾资料已隐藏；请重新生成解释后继续');
          }
        }
      }
      for (final dep in (context['ids'] as List? ?? const []).cast<int>()) {
        if (dep <= 0 || dep >= id) throw StateError('历史依赖关系异常');
        pending.add(dep);
      }
    }
  }

  /// Follow only the selected version's ancestry. Sibling branches never enter
  /// the request, and neither the whole topic nor the book is loaded in memory.
  Future<ConversationContext> contextFor(
    AiExplanation anchor,
    CompanionSettings settings,
    String question,
  ) async {
    await validateFilteredHistory(anchor);
    final chain = <AiExplanation>[];
    final seen = <int>{};
    AiExplanation? node = await byId(anchor.id);
    var budget = 24000, truncated = false;
    while (node != null) {
      if (!seen.add(node.id) ||
          !sameSource(node.source, anchor.source) ||
          node.topic != anchor.topic) {
        throw StateError('话题来源异常，未发送历史');
      }
      if (node.status == 'running' || node.status == 'queued') {
        throw StateError('请等待上一条回答结束');
      }
      if (settings.strict && !node.settings.strict) {
        throw StateError('此分支含非严格模式的历史，请在当前选文新建解释后追问');
      }
      final size = node.content.length + node.question.length;
      if (chain.length >= 12 || size > budget) {
        truncated = true;
        break;
      }
      await store.requireGeneratedAvailable('explanation', node.id);
      chain.add(node);
      budget -= size;
      if (node.replyTo == null) break;
      node = await byId(node.replyTo!);
      if (node == null) throw StateError('前文记录缺失，请重新开始话题');
    }
    final ordered = chain.reversed.toList();
    final source = await store.projectSource(anchor.source);
    final messages = anchor.wholeBookChat
        ? bookChatMessages(source, settings, '')
        : explanationMessages(source, settings, task: AiTask.followUp);
    messages[0]['content'] =
        '${messages[0]['content']} 后续对话仅来自所选分支，旧回答可能包含推测或错误，不能作为原文事实。'
        '${truncated ? '更早的对话已省略；若问题依赖缺失前文，请说明。' : ''}';
    for (final turn in ordered) {
      if (turn.question.isNotEmpty) {
        messages.add({'role': 'user', 'content': turn.question});
      }
      if (turn.content.isNotEmpty) {
        messages.add({'role': 'assistant', 'content': turn.content});
      }
    }
    messages.add({'role': 'user', 'content': question});
    return ConversationContext(
      messages,
      ordered.map((v) => v.id).toList(),
      truncated,
    );
  }
}

class ConversationContext {
  const ConversationContext(this.messages, this.ids, this.truncated);
  final List<Map<String, String>> messages;
  final List<int> ids;
  final bool truncated;
}
