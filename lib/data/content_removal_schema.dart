/// Only app-owned names may be stripped from an exported database snapshot.
/// Imported archives still reject every trigger, including these names.
const generatedRemovalKinds = {
  'explanation',
  'idea_run',
  'analysis_output',
  'report_version',
};

class GeneratedRemovalShape {
  const GeneratedRemovalShape(
    this.table,
    this.from,
    this.owner,
    this.payload,
    this.identity,
  );
  final String table, from, owner;
  final Map<String, String> payload;
  final List<String> identity;
  String get identityChanged =>
      [for (final column in identity) 'NEW.$column IS NOT OLD.$column']
          .join(' OR ');
  String empty(String prefix) => [
    for (final field in payload.entries)
      "$prefix.${field.key}='${field.value}'",
    "$prefix.status NOT IN ('running','queued','complete')",
    if (table == 'analysis_outputs') ...[
      'NOT EXISTS (SELECT 1 FROM analysis_facts f WHERE f.output_id=$prefix.id)',
      'NOT EXISTS (SELECT 1 FROM analysis_search x WHERE x.output_id=$prefix.id)',
    ],
  ].join(' AND ');
}

const generatedRemovalShapes = {
  'explanation': GeneratedRemovalShape(
    'ai_explanations',
    'ai_explanations g',
    'g.book_id',
    {'content': ''},
    ['id', 'book_id', 'start', 'end', 'source'],
  ),
  'idea_run': GeneratedRemovalShape(
    'idea_runs',
    'idea_runs g',
    'g.book_id',
    {'content': ''},
    ['id', 'book_id', 'idea_id', 'snapshot'],
  ),
  'analysis_output': GeneratedRemovalShape(
    'analysis_outputs',
    'analysis_outputs g JOIN analysis_segments s ON s.id=g.segment_id JOIN analysis_jobs j ON j.id=s.job_id',
    'j.book_id',
    {'content': '', 'summary': ''},
    ['id', 'segment_id', 'input_hash', 'source_json'],
  ),
  'report_version': GeneratedRemovalShape(
    'report_versions',
    'report_versions g JOIN report_nodes n ON n.id=g.node_id JOIN reports r ON r.id=n.report_id',
    'r.book_id',
    {'content': '', 'parsed_json': '{}'},
    ['id', 'node_id'],
  ),
};

/// Canonical payload and derived presentation/search metadata. Personal reading
/// intervals, chapter edits, notes, snapshots and historical AI bodies stay.
const removedSourcePayloadTables = [
  'blocks',
  'epub_runs',
  'epub_format',
  'epub_chapter_documents',
  'epub_chapter_documents_undo',
  'epub_links',
  'epub_navigation',
  'epub_anchors',
  'epub_navigation_state',
  'epub_documents',
  'markdown_blocks',
  'markdown_assets',
  'markdown_format',
  'comic_pages',
  'pdf_pages',
  'pdf_documents',
  'recall_chunks',
  'recall_state',
];

final contentRemovalTriggerNames = Set<String>.unmodifiable({
  for (final kind in generatedRemovalKinds)
    for (final suffix in ['owner', 'insert', 'write', 'delete'])
      'removed_${kind}_$suffix',
  'removed_generated_immutable',
  'removed_sources_immutable',
  for (final table in ['analysis_facts', 'analysis_search']) ...[
    'removed_${table}_insert',
    'removed_${table}_write',
  ],
  'removed_source_owner',
  'removed_source_insert',
  'removed_source_book_insert',
  'removed_source_book_write',
  'removed_source_fingerprint_insert',
  'removed_source_fingerprint_write',
  'removed_source_version_insert',
  'removed_source_version_write',
  'removed_source_current_write',
  'removed_source_family_insert',
  for (final table in removedSourcePayloadTables)
    for (final operation in ['insert', 'write'])
      'removed_source_${table}_$operation',
});

/// Canonical app-owned guards, shared by opening and restore sealing.
Map<String, String> contentRemovalTriggerStatements() {
  final statements = <String, String>{};
  for (final entry in generatedRemovalShapes.entries) {
    final kind = entry.key, shape = entry.value;
    statements['removed_${kind}_owner'] =
        '''CREATE TRIGGER IF NOT EXISTS removed_${kind}_owner
      BEFORE INSERT ON removed_generated
      WHEN NEW.kind='$kind' AND NOT EXISTS (
        SELECT 1 FROM ${shape.from} WHERE g.id=NEW.row_id
        AND ${shape.owner}=NEW.book_id AND ${shape.empty('g')})
      BEGIN SELECT RAISE(ABORT,'清理记录与已清空成果不匹配'); END''';
    // This guard applies to every repository and delayed async checkpoint.
    // REPLACE performs an insert, and its implicit delete may remove the
    // marker before an UPDATE guard could observe it. Refuse the insert
    // before SQLite handles any conflicting row, including empty replaces.
    statements['removed_${kind}_insert'] =
        '''CREATE TRIGGER IF NOT EXISTS removed_${kind}_insert
      BEFORE INSERT ON ${shape.table}
      WHEN EXISTS (SELECT 1 FROM removed_generated WHERE kind='$kind' AND row_id=NEW.id)
      BEGIN SELECT RAISE(ABORT,'已清理的成果不能被替换写入恢复'); END''';
    statements['removed_${kind}_write'] =
        '''CREATE TRIGGER IF NOT EXISTS removed_${kind}_write
      BEFORE UPDATE ON ${shape.table}
      WHEN EXISTS (SELECT 1 FROM removed_generated WHERE kind='$kind' AND row_id=OLD.id)
        AND (NOT (${shape.empty('NEW')}) OR ${shape.identityChanged})
      BEGIN SELECT RAISE(ABORT,'已清理的成果不能被迟到写入恢复'); END''';
    statements['removed_${kind}_delete'] =
        '''CREATE TRIGGER IF NOT EXISTS removed_${kind}_delete
      AFTER DELETE ON ${shape.table}
      BEGIN DELETE FROM removed_generated WHERE kind='$kind' AND row_id=OLD.id; END''';
  }
  for (final table in ['removed_generated', 'removed_sources']) {
    statements['${table}_immutable'] =
        '''CREATE TRIGGER IF NOT EXISTS ${table}_immutable
      BEFORE UPDATE ON $table
      BEGIN SELECT RAISE(ABORT,'清理身份记录不能改写'); END''';
  }
  for (final table in ['analysis_facts', 'analysis_search']) {
    for (final operation in ['INSERT', 'UPDATE']) {
      final suffix = operation == 'INSERT' ? 'insert' : 'write';
      statements['removed_${table}_$suffix'] =
          '''CREATE TRIGGER IF NOT EXISTS removed_${table}_$suffix
        BEFORE $operation ON $table
        WHEN EXISTS (SELECT 1 FROM removed_generated WHERE kind='analysis_output' AND row_id=NEW.output_id)
        BEGIN SELECT RAISE(ABORT,'已清理的解析资料不能被迟到写入恢复'); END''';
    }
  }
  statements['removed_source_owner'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_owner
    BEFORE INSERT ON removed_sources WHEN NOT EXISTS (
      SELECT 1 FROM books b JOIN book_versions v ON v.book_id=b.id
      JOIN book_families family ON family.id=v.family_id
      JOIN original_fingerprints f ON f.book_id=b.id
      WHERE b.id=NEW.book_id AND b.state='ready'
      AND family.current_book_id IS NOT NULL AND family.current_book_id<>b.id
      AND f.sha256=NEW.sha256 AND f.bytes=NEW.bytes
      AND b.units=NEW.units AND b.blocks=NEW.blocks
      ${removedSourcePayloadTables.map((table) => 'AND NOT EXISTS (SELECT 1 FROM $table t WHERE t.book_id=b.id)').join(' ')})
    BEGIN SELECT RAISE(ABORT,'旧来源清理身份与空正文或历史版本不匹配'); END''';
  statements['removed_source_insert'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_insert
    BEFORE INSERT ON removed_sources
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.book_id)
    BEGIN SELECT RAISE(ABORT,'旧来源清理身份不能被替换'); END''';
  for (final table in removedSourcePayloadTables) {
    for (final operation in ['INSERT', 'UPDATE']) {
      final suffix = operation == 'INSERT' ? 'insert' : 'write';
      statements['removed_source_${table}_$suffix'] =
          '''CREATE TRIGGER IF NOT EXISTS removed_source_${table}_$suffix
        BEFORE $operation ON $table
        WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.book_id)
        BEGIN SELECT RAISE(ABORT,'已清理的旧来源不能重新填入正文或排版索引'); END''';
    }
  }
  statements['removed_source_book_insert'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_book_insert
    BEFORE INSERT ON books
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.id)
    BEGIN SELECT RAISE(ABORT,'已清理的原文身份不能被替换'); END''';
  statements['removed_source_book_write'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_book_write
    BEFORE UPDATE ON books
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=OLD.id)
    AND (NEW.id IS NOT OLD.id OR NEW.path IS NOT OLD.path OR NEW.kind IS NOT OLD.kind
      OR NEW.units IS NOT OLD.units OR NEW.blocks IS NOT OLD.blocks OR NEW.state IS NOT OLD.state)
    BEGIN SELECT RAISE(ABORT,'已清理的原文身份和坐标不能改写'); END''';
  statements['removed_source_fingerprint_insert'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_fingerprint_insert
    BEFORE INSERT ON original_fingerprints
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.book_id)
    BEGIN SELECT RAISE(ABORT,'已清理的原文件指纹不能被替换'); END''';
  statements['removed_source_fingerprint_write'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_fingerprint_write
    BEFORE UPDATE ON original_fingerprints
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=OLD.book_id)
    AND (NEW.book_id IS NOT OLD.book_id OR NEW.format IS NOT OLD.format
      OR NEW.bytes IS NOT OLD.bytes OR NEW.sha256 IS NOT OLD.sha256)
    BEGIN SELECT RAISE(ABORT,'已清理的原文件指纹不能改写'); END''';
  statements['removed_source_version_insert'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_version_insert
    BEFORE INSERT ON book_versions
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.book_id)
    BEGIN SELECT RAISE(ABORT,'已清理的原文版本不能被替换'); END''';
  statements['removed_source_version_write'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_version_write
    BEFORE UPDATE ON book_versions
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=OLD.book_id)
    AND (NEW.book_id IS NOT OLD.book_id OR NEW.family_id IS NOT OLD.family_id
      OR NEW.revision IS NOT OLD.revision OR NEW.parent_book_id IS NOT OLD.parent_book_id)
    BEGIN SELECT RAISE(ABORT,'已清理的原文版本不能改指到其他书籍'); END''';
  statements['removed_source_current_write'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_current_write
    BEFORE UPDATE ON book_families
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.current_book_id)
    BEGIN SELECT RAISE(ABORT,'已清理的旧来源不能成为当前原文'); END''';
  statements['removed_source_family_insert'] =
      '''CREATE TRIGGER IF NOT EXISTS removed_source_family_insert
    BEFORE INSERT ON book_families
    WHEN EXISTS (SELECT 1 FROM removed_sources WHERE book_id=NEW.current_book_id)
      OR EXISTS (SELECT 1 FROM book_versions v JOIN removed_sources c ON c.book_id=v.book_id WHERE v.family_id=NEW.id)
    BEGIN SELECT RAISE(ABORT,'包含已清理旧来源的版本关系不能被替换'); END''';
  return Map.unmodifiable(statements);
}
