part of 'reader_store.dart';

extension ContentRemovals on ReaderStore {
  Future<void> _createContentRemovalTables() async {
    await customStatement('''CREATE TABLE IF NOT EXISTS removed_generated (
      kind TEXT NOT NULL CHECK(kind IN ('explanation','idea_run','analysis_output','report_version')),
      row_id INTEGER NOT NULL CHECK(row_id>0),
      book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
      preview_sha256 TEXT NOT NULL CHECK(length(preview_sha256)=64 AND preview_sha256 NOT GLOB '*[^0-9a-f]*'),
      payload_bytes INTEGER NOT NULL CHECK(payload_bytes>=0),
      removed TEXT NOT NULL CHECK(length(removed) BETWEEN 1 AND 100),
      PRIMARY KEY(kind,row_id)) WITHOUT ROWID''');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS removed_generated_book ON removed_generated(book_id,kind,row_id)',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS removed_sources (
      book_id INTEGER PRIMARY KEY REFERENCES books(id) ON DELETE CASCADE,
      sha256 TEXT NOT NULL CHECK(length(sha256)=64 AND sha256 NOT GLOB '*[^0-9a-f]*'),
      bytes INTEGER NOT NULL CHECK(bytes>=0), units INTEGER NOT NULL CHECK(units>=0),
      blocks INTEGER NOT NULL CHECK(blocks>=0),
      removed TEXT NOT NULL CHECK(length(removed) BETWEEN 1 AND 100))''');
    await _installContentRemovalTriggers();
  }

  Future<void> _installContentRemovalTriggers() async {
    final statements = contentRemovalTriggerStatements();
    if (statements.length != contentRemovalTriggerNames.length ||
        !statements.keys.toSet().containsAll(contentRemovalTriggerNames)) {
      throw StateError('清理保护规则结构不完整');
    }
    final installed = {
      for (final row in await customSelect(
        "SELECT name,sql FROM sqlite_master WHERE type='trigger'",
      ).get())
        row.read<String>('name'): row.read<String>('sql'),
    };
    String normalized(String sql) => sql
        .replaceFirst(
          RegExp(
            r'^CREATE\s+TRIGGER\s+IF\s+NOT\s+EXISTS\s+',
            caseSensitive: false,
          ),
          'CREATE TRIGGER ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    for (final entry in statements.entries) {
      final old = installed[entry.key];
      if (old != null && normalized(old) == normalized(entry.value)) continue;
      // Only trusted app code is installed. Known stale definitions are replaced;
      // incoming archives continue to reject every executable schema object.
      await customStatement('DROP TRIGGER IF EXISTS "${entry.key}"');
      await customStatement(entry.value);
    }
  }

  Future<bool> generatedRemoved(String kind, int id) async {
    if (!generatedRemovalKinds.contains(kind) || id < 1) {
      throw ArgumentError('生成成果身份无效');
    }
    return await customSelect(
          'SELECT 1 FROM removed_generated WHERE kind=? AND row_id=?',
          variables: [Variable(kind), Variable(id)],
        ).getSingleOrNull() !=
        null;
  }

  Future<void> requireGeneratedAvailable(String kind, int id) async {
    if (await generatedRemoved(kind, id)) {
      throw StateError('这份 AI 成果已手动清理；原始点子和历史身份仍保留，请手动开始新任务');
    }
  }

  Future<bool> sourceRemoved(int bookId) async {
    if (bookId < 1) throw ArgumentError('原文身份无效');
    return await customSelect(
          'SELECT 1 FROM removed_sources WHERE book_id=?',
          variables: [Variable(bookId)],
        ).getSingleOrNull() !=
        null;
  }

  Future<void> requireSourceAvailable(int bookId) async {
    if (await sourceRemoved(bookId)) {
      throw StateError('这个旧原文版本已手动清理；保留的引用不会改指到新版');
    }
  }
}
