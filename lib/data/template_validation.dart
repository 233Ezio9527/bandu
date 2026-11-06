import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../ai/template_preferences.dart';

/// Bounded, data-only validation shared by full and selective restore. Legacy
/// flat templates remain valid; new wrapper fields and local-font references
/// are explicit, and a restored default can never be ambiguous.
void validateCompanionTemplates(Database db) {
  if (db
      .select(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='companion_templates'",
      )
      .isEmpty) {
    return;
  }
  if (db
      .select(
        "SELECT 1 FROM companion_templates WHERE typeof(name)<>'text' OR typeof(config)<>'text' OR length(name)<1 OR length(name)>40 OR length(config)>65536 LIMIT 1",
      )
      .isNotEmpty) {
    throw const FormatException('备份模板名称或配置超出支持范围');
  }
  final rows = db.select(
    'SELECT name,config FROM companion_templates LIMIT 101',
  );
  if (rows.length > 100) throw const FormatException('备份模板数量超限');
  var defaults = 0;
  for (final row in rows) {
    try {
      final entry = CompanionTemplateEntry.decode(
        row['name'] as String,
        row['config'] as String,
      );
      if (entry.isDefault) defaults++;
      if (entry.reading.font.startsWith('local:') &&
          db.select('SELECT id FROM local_fonts WHERE id=?', [
            entry.reading.font,
          ]).isEmpty) {
        throw const FormatException('备份模板引用了缺失字体');
      }
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('备份模板结构无效');
    }
  }
  if (defaults > 1) throw const FormatException('备份中的新书默认模板不唯一');
  if (db
      .select(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='companion_settings'",
      )
      .isEmpty) {
    return;
  }
  // A cursor prevents materializing all per-book settings. This metadata never
  // grants a task permission; selective restore removes it before insertion.
  if (db
      .select(
        "SELECT 1 FROM companion_settings WHERE typeof(config)<>'text' OR length(config)>65536 LIMIT 1",
      )
      .isNotEmpty) {
    throw const FormatException('备份中的伴读设置超出支持范围');
  }
  var cursor = 0;
  while (true) {
    final rows = db.select(
      'SELECT book_id,config FROM companion_settings WHERE book_id>? ORDER BY book_id LIMIT 1',
      [cursor],
    );
    if (rows.isEmpty) break;
    final row = rows.single;
    cursor = row['book_id'] as int;
    try {
      final config = jsonDecode(row['config'] as String) as Map;
      if (config.containsKey('deferDefaultProfile') &&
          (config['deferDefaultProfile'] != true ||
              config['profileId'] != null)) {
        throw const FormatException('备份中的待绑定 API 元数据无效');
      }
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('备份中的伴读设置无效');
    }
  }
}
