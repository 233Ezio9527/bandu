import 'dart:convert';

import 'restore_row_schema.dart';
import '../ai/template_preferences.dart';
import '../ideas/discussion_draft.dart';

/// A domain is a persisted table name, except `usage_calls` (the ledger's
/// alternate identity) and `usage_cursors` (a historical range boundary).
class RestoreReference {
  const RestoreReference(this.domain, this.identity);
  final String domain;
  final Object identity;

  @override
  bool operator ==(Object other) =>
      other is RestoreReference &&
      other.domain == domain &&
      other.identity == identity;
  @override
  int get hashCode => Object.hash(domain, identity);
  @override
  String toString() => '$domain:$identity';
}

class RestoreIdentityMaps {
  const RestoreIdentityMaps({required this.ids, this.paths = const {}});
  final Map<String, Map<Object, Object>> ids;
  final Map<String, String> paths;

  Object resolve(String domain, Object old) {
    final value = ids[domain]?[old];
    if (value == null ||
        (old is int && value is! int) ||
        (old is String && value is! String) ||
        (value is int && value <= 0 && domain != 'usage_cursors') ||
        (value is String && value.isEmpty)) {
      throw FormatException('缺少有效的恢复身份映射：$domain:$old');
    }
    return value;
  }
}

typedef _Identity = Object Function(String domain, Object value);

/// Schema-specific references and rewrites share exactly the same visitors.
/// Free text, coordinates, ordinals, token counts, material reference indexes,
/// hashes and JSON values with unrelated `id` keys are deliberately opaque.
class RestoreRowCodec {
  static const primaryIdentityColumns = restorePrimaryIdentityColumns;
  static const additionalIdentityColumns = <String, Map<String, String>>{
    'ai_usage_attempts': {'call_id': 'usage_calls'},
    'reading_visits': {'session': 'reading_sessions'},
  };
  static final supportedTables = Set<String>.unmodifiable(
    restoreSqlReferences.keys,
  );
  static const excludedTables = <String>{
    'recall_chunks',
    'recall_state',
    'recall_fts',
    'recall_fts_config',
    'recall_fts_data',
    'recall_fts_docsize',
    'recall_fts_idx',
    'analysis_search',
    'analysis_search_state',
    'analysis_fts',
    'analysis_fts_config',
    'analysis_fts_data',
    'analysis_fts_docsize',
    'analysis_fts_idx',
    'file_cleanup',
  };
  static const managedPathColumns = <String, List<String>>{
    'books': ['path'],
    'pdf_documents': ['source_path'],
    'chapter_undo_meta': ['source_path'],
    'book_library': ['cover'],
  };

  static void _check(String table) {
    if (!supportedTables.contains(table)) {
      throw FormatException('尚不支持恢复的数据表：$table');
    }
  }

  static Set<RestoreReference> references(
    String table,
    Map<String, Object?> row,
  ) {
    final result = <RestoreReference>{};
    _visit(table, row, (domain, identity) {
      result.add(RestoreReference(domain, identity));
      return identity;
    }, own: false);
    final pk = primaryIdentityColumns[table];
    if (pk?.length == 1 && row[pk!.single] != null) {
      result.remove(RestoreReference(table, row[pk.single]!));
    }
    return Set.unmodifiable(result);
  }

  /// Ownership excludes provenance references and cross-book snapshots. A
  /// selected result can therefore require another book without silently
  /// selecting that book or its personal records.
  static Set<RestoreReference> ownershipReferences(
    String table,
    Map<String, Object?> row,
  ) {
    _check(table);
    if (table == 'books' || table == 'book_families') {
      return {RestoreReference(table, _identity(row['id']))};
    }
    if (row['book_id'] != null) {
      return {RestoreReference('books', _identity(row['book_id']))};
    }
    final owner = switch (table) {
      'idea_tags' || 'idea_revisions' => ('idea_id', 'ideas'),
      'ai_drafts' => ('topic_id', 'ai_explanations'),
      'analysis_segments' => ('job_id', 'analysis_jobs'),
      'analysis_outputs' => ('segment_id', 'analysis_segments'),
      'analysis_facts' => ('output_id', 'analysis_outputs'),
      'report_nodes' => ('report_id', 'reports'),
      'report_inputs' || 'report_versions' => ('node_id', 'report_nodes'),
      'report_edges' => ('parent_id', 'report_nodes'),
      'idea_summary_edits' => ('run_id', 'idea_runs'),
      'restore_usage_origins' => ('attempt_id', 'ai_usage_attempts'),
      _ => null,
    };
    if (owner != null) {
      return {RestoreReference(owner.$2, _identity(row[owner.$1]))};
    }
    if (table == 'idea_drafts') {
      final result = <RestoreReference>{};
      var first = true;
      _draftName(row['name'], (domain, identity) {
        if (first) result.add(RestoreReference(domain, identity));
        first = false;
        return identity;
      });
      return result;
    }
    return const {};
  }

  static Map<String, Object?> rewrite(
    String table,
    Map<String, Object?> row,
    RestoreIdentityMaps maps,
  ) {
    final result = _visit(table, row, maps.resolve, own: true);
    for (final column in managedPathColumns[table] ?? const <String>[]) {
      if (!result.containsKey(column)) continue;
      final value = result[column];
      if (value == null || value == '') continue;
      if (value is! String || maps.paths[value] == null) {
        throw FormatException('缺少受管文件恢复映射：$table.$column');
      }
      result[column] = maps.paths[value];
    }
    if (table == 'reports' && row['after_usage'] != null) {
      final value = row['after_usage'];
      if (value is! int || value < 0) throw const FormatException('报告用量边界无效');
      result['after_usage'] = value == 0
          ? 0
          : maps.resolve('usage_cursors', value);
    }
    return result;
  }

  static Map<String, Object?> _visit(
    String table,
    Map<String, Object?> original,
    _Identity map, {
    required bool own,
  }) {
    _check(table);
    final row = Map<String, Object?>.of(original);
    if (own) {
      for (final column in primaryIdentityColumns[table] ?? const <String>[]) {
        _field(
          row,
          column,
          table == 'restored_usage_links' ? 'usage_positions' : table,
          map,
        );
      }
      for (final entry
          in (additionalIdentityColumns[table] ?? const {}).entries) {
        _field(row, entry.key, entry.value, map);
      }
    }
    for (final ref in restoreSqlReferences[table]!.entries) {
      _field(row, ref.key, ref.value, map);
    }
    if (table == 'removed_generated') {
      final domain = switch (row['kind']) {
        'explanation' => 'ai_explanations',
        'idea_run' => 'idea_runs',
        'analysis_output' => 'analysis_outputs',
        'report_version' => 'report_versions',
        _ => throw const FormatException('清理记录类型无法恢复'),
      };
      _field(row, 'row_id', domain, map);
    }
    switch (table) {
      case 'api_profiles':
        _json(row, 'config', (j) {
          final profile = _object(_profile(j, map));
          // Importing a book must not change the local interface default.
          // Historical profile snapshots retain their original value below.
          profile['isDefault'] = false;
          return profile;
        });
      case 'companion_settings':
        _json(row, 'config', (j) {
          final value = _object(_settings(j, map));
          // Only explicitly local, unbound settings may await a local default.
          // Incoming preferences must never borrow an existing local key.
          if (own) value.remove('deferDefaultProfile');
          return value;
        });
      case 'companion_templates':
        _json(row, 'config', (j) {
          final value = _object(_settings(j, map));
          // The reserved wrapper has a closed field schema; no hidden identity
          // can bypass this typed font reference visitor.
          CompanionTemplateEntry.decode(
            original['name'] as String,
            jsonEncode(value),
          );
          final meta = value['_template'];
          if (meta != null) {
            final reading = _object(_object(meta)['reading']);
            if (reading['font'] is String &&
                (reading['font'] as String).startsWith('local:')) {
              _field(reading, 'font', 'local_fonts', map);
            }
            if (own) _object(meta)['isDefault'] = false;
          }
          if (own) value.remove('deferDefaultProfile');
          return value;
        });
      case 'reading_options':
        _json(row, 'config', (j) {
          final value = _object(j);
          if (value['font'] is String &&
              (value['font'] as String).startsWith('local:')) {
            _field(value, 'font', 'local_fonts', map);
          }
          return value;
        });
      case 'ai_explanations':
        _json(row, 'profile', (j) => _profile(j, map));
        _json(row, 'settings', (j) => _settings(j, map));
        _json(row, 'context', (j) => _aiContext(j, map));
      case 'ideas':
        _json(row, 'attachments', (j) => _attachments(j, map));
      case 'idea_revisions':
        _json(row, 'context', (j) => _revision(j, map));
      case 'idea_runs':
        _json(row, 'settings', (j) => _settings(j, map));
        _json(row, 'snapshot', (j) => _ideaSnapshot(j, map));
      case 'idea_drafts':
        row['name'] = _draftName(row['name'], map);
        _draftBody(row, original['name'] as String, map);
      case 'analysis_jobs':
        _json(row, 'estimate_json', (j) {
          final value = _object(j);
          _field(value, 'bookId', 'books', map);
          _field(value, 'profileId', 'api_profiles', map);
          return value;
        });
      case 'analysis_outputs':
        _json(row, 'source_json', (j) {
          final value = _object(j);
          _field(value, 'bookId', 'books', map);
          return value;
        });
        _json(row, 'profile_json', (j) => _profile(j, map));
      case 'reports':
        _json(row, 'settings_json', (j) => _settings(j, map));
      case 'report_versions':
        _json(row, 'profile_json', (j) => _profile(j, map));
    }
    return row;
  }

  static Object _identity(Object? value) {
    if ((value is int && value > 0) || (value is String && value.isNotEmpty)) {
      return value!;
    }
    throw const FormatException('恢复引用身份无效');
  }

  static void _field(Map row, String key, String domain, _Identity map) {
    final value = row[key];
    if (value == null || value == '') return;
    row[key] = map(domain, _identity(value));
  }

  static void _listField(Map row, String key, String domain, _Identity map) {
    final value = row[key];
    if (value == null) return;
    if (value is! List) throw FormatException('恢复引用列表无效：$key');
    row[key] = [for (final id in value) map(domain, _identity(id))];
  }

  static Map<String, dynamic> _object(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('恢复结构化快照格式无效');
    }
    return value;
  }

  static void _json(Map row, String key, Object? Function(Object?) visit) {
    final encoded = row[key];
    if (encoded == null) return;
    if (encoded is! String) throw FormatException('恢复 JSON 字段无效：$key');
    row[key] = jsonEncode(visit(jsonDecode(encoded)));
  }

  static Object _profile(Object? raw, _Identity map) {
    final value = _object(raw);
    _field(value, 'id', 'api_profiles', map);
    // Device-local secret identities never cross a restore boundary.
    value.remove('credentialRef');
    return value;
  }

  static Object _settings(Object? raw, _Identity map) {
    final value = _object(raw);
    _field(value, 'profileId', 'api_profiles', map);
    _field(value, 'fallbackProfileId', 'api_profiles', map);
    final routes = value['taskRoutes'];
    if (routes != null) {
      for (final route in _object(routes).values) {
        _field(_object(route), 'profileId', 'api_profiles', map);
      }
    }
    return value;
  }

  static Object _attachments(Object? raw, _Identity map) {
    if (raw is! List) throw const FormatException('恢复附带上下文格式无效');
    for (final item in raw) {
      final value = _object(item);
      _field(value, 'book', 'books', map);
      _field(value, 'explanation', 'ai_explanations', map);
    }
    return raw;
  }

  static Object _revision(Object? raw, _Identity map) {
    final value = _object(raw);
    _field(value, 'explanation', 'ai_explanations', map);
    if (value.containsKey('attachments')) {
      _attachments(value['attachments'], map);
    }
    return value;
  }

  static Object _aiContext(Object? raw, _Identity map) {
    final value = _object(raw);
    _listField(value, 'ids', 'ai_explanations', map);
    final sources = value['recallSources'];
    if (sources != null) {
      if (sources is! List) throw const FormatException('恢复回顾来源格式无效');
      for (final source in sources) {
        _field(_object(source), 'b', 'books', map);
      }
    }
    final materials = value['materials'];
    if (materials != null) {
      if (materials is! List) throw const FormatException('恢复资料凭据格式无效');
      for (final material in materials) {
        _field(_object(material), 'id', 'analysis_outputs', map);
      }
    }
    return value;
  }

  static Object _ideaSnapshot(Object? raw, _Identity map) {
    final value = _object(raw);
    _listField(value, 'ids', 'ideas', map);
    _listField(value, 'context', 'idea_runs', map);
    final notes = value['notes'];
    if (notes != null) {
      if (notes is! List) throw const FormatException('恢复点子快照格式无效');
      for (final item in notes) {
        final note = _object(item);
        _field(note, 'id', 'ideas', map);
        _field(note, 'book', 'books', map);
        _revision(note, map);
      }
    }
    final sources = value['sourceBooks'];
    if (sources != null) {
      if (sources is! List) throw const FormatException('恢复跨书来源格式无效');
      for (final item in sources) {
        final source = _object(item);
        _field(source, 'book', 'books', map);
        if (source.containsKey('settings')) {
          _settings(source['settings'], map);
        }
      }
    }
    final edit = value['summaryEdit'];
    if (edit != null) {
      final item = _object(edit);
      _field(item, 'id', 'idea_summary_edits', map);
      _field(item, 'run', 'idea_runs', map);
    }
    return value;
  }

  static String _draftName(Object? raw, _Identity map) {
    if (raw is! String) throw const FormatException('恢复草稿名称无效');
    final fresh = RegExp(r'^new:([1-9][0-9]*):(0|[1-9][0-9]*)$')
        .firstMatch(raw);
    if (fresh != null) {
      final book = map('books', int.parse(fresh[1]!));
      final explanation = int.parse(fresh[2]!);
      return 'new:$book:${explanation == 0 ? 0 : map('ai_explanations', explanation)}';
    }
    final match = RegExp(r'^(summary|reply|summary-edit|edit):([1-9][0-9]*)$')
        .firstMatch(raw);
    if (match == null) throw const FormatException('尚不支持恢复的草稿名称');
    final domain = switch (match[1]!) {
      'summary' => 'books',
      'reply' || 'edit' => 'ideas',
      _ => 'idea_runs',
    };
    return '${match[1]}:${map(domain, int.parse(match[2]!))}';
  }

  static void _draftBody(Map row, String name, _Identity map) {
    if (!name.startsWith('new:') &&
        !name.startsWith('summary:') &&
        !name.startsWith('reply:') &&
        !name.startsWith('edit:')) {
      return;
    }
    final text = row['body'];
    if (text is! String) throw const FormatException('恢复草稿内容无效');
    if (name.startsWith('edit:') && text.isEmpty) return;
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      if (name.startsWith('edit:')) rethrow;
      // Legacy drafts are plain reader-authored text, even JSON-like text.
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      if (name.startsWith('edit:')) {
        throw const FormatException('恢复点子编辑草稿格式无效');
      }
      return;
    }
    if (name.startsWith('edit:')) {
      if (decoded['format'] != 'bandu-idea-edit-v1' ||
          decoded['context'] is! Map<String, dynamic>) {
        throw const FormatException('恢复点子编辑草稿格式无效');
      }
      _revision(decoded['context'], map);
      row['body'] = jsonEncode(decoded);
    } else if (name.startsWith('new:')) {
      if (decoded['context'] != null) {
        _revision(decoded['context'], map);
        row['body'] = jsonEncode(decoded);
      }
    } else if (name.startsWith('reply:') &&
        decoded['format'] == 'bandu-idea-reply-v1') {
      try {
        DiscussionReplyDraft.decode(text);
      } on StateError {
        throw const FormatException('恢复点子追问草稿格式无效');
      }
      _field(decoded, 'parent', 'idea_runs', map);
      row['body'] = jsonEncode(decoded);
    } else if (decoded['format'] == 'bandu-summary-reply-v1') {
      _field(decoded, 'parent', 'idea_runs', map);
      _field(decoded, 'edit', 'idea_summary_edits', map);
      row['body'] = jsonEncode(decoded);
    }
  }
}
