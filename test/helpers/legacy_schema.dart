import 'package:sqlite3/sqlite3.dart';
import 'package:bandu_reader/data/content_removal_schema.dart';

/// Fixture-only: tests construct an older database from the current schema.
/// Remove tables absent from the requested version before lowering user_version.
/// Call before other schema edits: current triggers can reference tables that
/// an older fixture removes and otherwise make later ALTER TABLE statements fail.
/// Production never downgrades a library.
void removeFutureFixtureTables(Database database, int version) {
  if (version < 30) {
    for (final name in contentRemovalTriggerNames) {
      database.execute('DROP TRIGGER IF EXISTS "$name"');
    }
    database.execute('DROP TABLE IF EXISTS removed_generated');
    database.execute('DROP TABLE IF EXISTS removed_sources');
  }
  if (version < 28) {
    database.execute('DROP TABLE IF EXISTS book_versions');
    database.execute('DROP TABLE IF EXISTS book_families');
  }
  if (version < 27) {
    database.execute('DROP INDEX IF EXISTS epub_run_document_offset');
    database.execute('DROP TABLE IF EXISTS epub_chapter_documents');
    database.execute('DROP TABLE IF EXISTS epub_chapter_documents_undo');
  }
  if (version < 26) database.execute('DROP TABLE IF EXISTS idea_summary_edits');
  if (version < 25) {
    database.execute('DROP TABLE IF EXISTS original_fingerprints');
  }
  if (version < 24) database.execute('DROP TABLE IF EXISTS local_fonts');
  if (version < 22) {
    for (final table in [
      'markdown_blocks',
      'markdown_assets',
      'markdown_format',
    ]) {
      database.execute('DROP TABLE IF EXISTS $table');
    }
  }
  if (version < 21) {
    for (final table in [
      'epub_links',
      'epub_navigation',
      'epub_anchors',
      'epub_navigation_state',
      'epub_documents',
    ]) {
      database.execute('DROP TABLE IF EXISTS $table');
    }
  }
  if (version < 20) {
    for (final column in [
      'reported_input',
      'reported_output',
      'reported_cached_input',
      'pricing_json',
    ]) {
      if (database
          .select('PRAGMA table_info(ai_usage_attempts)')
          .any((row) => row['name'] == column)) {
        database.execute('ALTER TABLE ai_usage_attempts DROP COLUMN $column');
      }
    }
  }
  if (version < 19) {
    database.execute('DROP INDEX IF EXISTS idea_active_order');
    database.execute('DROP INDEX IF EXISTS idea_book_active_order');
    database.execute('DROP TABLE IF EXISTS idea_revisions');
    for (final column in ['title', 'favorite', 'deleted', 'updated']) {
      if (database
          .select('PRAGMA table_info(ideas)')
          .any((row) => row['name'] == column)) {
        database.execute('ALTER TABLE ideas DROP COLUMN $column');
      }
    }
  }
  if (version < 18) {
    database.execute('DROP INDEX IF EXISTS ai_usage_report_order');
    if (database
        .select('PRAGMA table_info(ai_usage_attempts)')
        .any((row) => row['name'] == 'report_id')) {
      database.execute('ALTER TABLE ai_usage_attempts DROP COLUMN report_id');
    }
    for (final table in [
      'report_versions',
      'report_edges',
      'report_inputs',
      'report_nodes',
      'reports',
    ]) {
      database.execute('DROP TABLE IF EXISTS $table');
    }
    database.execute('DROP INDEX IF EXISTS analysis_output_segment');
    for (final table in [
      'analysis_fts',
      'analysis_search',
      'analysis_search_state',
    ]) {
      database.execute('DROP TABLE IF EXISTS $table');
    }
  }
  if (version < 16) {
    database.execute('DROP TABLE IF EXISTS ai_usage_attempts');
  } else if (version < 17) {
    database.execute('DROP INDEX IF EXISTS ai_usage_job_order');
    database.execute(
      'ALTER TABLE ai_usage_attempts DROP COLUMN analysis_job_id',
    );
  }
  if (version < 17) {
    for (final table in [
      'analysis_facts',
      'analysis_outputs',
      'analysis_segments',
      'analysis_jobs',
      'analysis_settings',
    ]) {
      database.execute('DROP TABLE IF EXISTS $table');
    }
  }
  if (version < 15) {
    database.execute('DROP TABLE IF EXISTS page_bookmarks');
  }
  if (version < 14) {
    database.execute('DROP TABLE IF EXISTS pdf_pages');
    database.execute('DROP TABLE IF EXISTS pdf_documents');
  }
  if (version < 13) {
    database.execute('DROP TABLE IF EXISTS comic_pages');
  }
}
