part of 'reader_store.dart';

class RuleTemplate {
  const RuleTemplate(this.name, this.kind, this.config, this.updated);
  final String name, kind, updated;
  final Map<String, dynamic> config;
  List<TextFilterRule> get filters => [
    for (final row in config['rules'] as List)
      TextFilterRule.fromJson(row as Map),
  ];
  ChapterRulePreferences get chapters =>
      ChapterRulePreferences.fromJson(config);
}

class ReadingVisit {
  const ReadingVisit(
    this.id,
    this.bookId,
    this.title,
    this.position,
    this.chapterOrdinal,
    this.created,
    this.updated,
    this.units, {
    this.kind = 'text',
  });
  final int id, bookId, position, units;
  final int? chapterOrdinal;
  final String title, created, updated;
  final String kind;
}

extension ReadingTools on ReaderStore {
  Future<void> _createReadingTools() async {
    await customStatement('''CREATE TABLE rule_templates (
      kind TEXT NOT NULL CHECK(kind IN ('filters','chapters')),
      name TEXT NOT NULL, config TEXT NOT NULL, updated TEXT NOT NULL,
      PRIMARY KEY(kind,name)) WITHOUT ROWID''');
    await customStatement('''CREATE TABLE chapter_undo (
      book_id INTEGER NOT NULL REFERENCES books(id), ordinal INTEGER NOT NULL,
      title TEXT NOT NULL, path TEXT NOT NULL, start INTEGER NOT NULL, end INTEGER NOT NULL,
      PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID''');
    await customStatement('''CREATE TABLE chapter_undo_meta (
      book_id INTEGER PRIMARY KEY REFERENCES books(id), source_path TEXT NOT NULL,
      units INTEGER NOT NULL, blocks INTEGER NOT NULL)''');
    await customStatement(
      '''CREATE TABLE reading_visits (
      id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books(id),
      session TEXT NOT NULL UNIQUE, position INTEGER NOT NULL CHECK(position>=0),
      chapter_ordinal INTEGER, created TEXT NOT NULL, updated TEXT NOT NULL)''',
    );
    await customStatement(
      'CREATE INDEX visits_book ON reading_visits(book_id,id)',
    );
  }

  void _templateKind(String kind) {
    if (!['filters', 'chapters'].contains(kind)) throw ArgumentError('模板类型无效');
  }

  Map<String, dynamic> _templateConfig(
    String kind,
    Map<String, dynamic> config,
  ) {
    _templateKind(kind);
    if (kind == 'chapters') {
      return ChapterRulePreferences.fromJson(config).toJson();
    }
    final rules = [
      for (final item in config['rules'] as List)
        TextFilterRule.fromJson(item as Map),
    ];
    TextFilterPolicy(rules);
    return {
      'rules': [for (final r in rules) r.toJson()],
    };
  }

  Future<List<RuleTemplate>> ruleTemplates(String kind, {String? after}) async {
    _templateKind(kind);
    final rows = await customSelect(
      '''SELECT * FROM rule_templates WHERE kind=?
      ${after == null ? '' : 'AND name>?'} ORDER BY name LIMIT 20''',
      variables: [Variable(kind), if (after != null) Variable(after)],
    ).get();
    return [
      for (final row in rows)
        RuleTemplate(
          row.read<String>('name'),
          kind,
          _templateConfig(
            kind,
            jsonDecode(row.read<String>('config')) as Map<String, dynamic>,
          ),
          row.read<String>('updated'),
        ),
    ];
  }

  Future<bool> hasRuleTemplate(String kind, String name) async {
    _templateKind(kind);
    return await customSelect(
          'SELECT 1 FROM rule_templates WHERE kind=? AND name=?',
          variables: [Variable(kind), Variable(name.trim())],
        ).getSingleOrNull() !=
        null;
  }

  Future<void> saveRuleTemplate(
    String kind,
    String name,
    Map<String, dynamic> config, {
    bool replace = false,
  }) async {
    _templateKind(kind);
    name = name.trim();
    if (name.isEmpty ||
        name.length > 60 ||
        RegExp(r'[\x00-\x1f]').hasMatch(name)) {
      throw ArgumentError('模板名称为 1–60 字，不能包含换行或控制字符');
    }
    final raw = jsonEncode(_templateConfig(kind, config));
    if (raw.length > 128000) throw ArgumentError('模板内容过长');
    await transaction(() async {
      final exists = await hasRuleTemplate(kind, name);
      if (exists && !replace) throw StateError('同名模板已存在，请确认替换');
      final count = (await customSelect(
        'SELECT count(*) n FROM rule_templates WHERE kind=?',
        variables: [Variable(kind)],
      ).getSingle()).read<int>('n');
      if (!exists && count >= 1000) {
        throw StateError('此类模板已达 1000 个，请先清理不再使用的模板');
      }
      await customStatement(
        '''INSERT INTO rule_templates VALUES(?,?,?,?) ON CONFLICT(kind,name)
        DO UPDATE SET config=excluded.config,updated=excluded.updated''',
        [kind, name, raw, DateTime.now().toUtc().toIso8601String()],
      );
    });
  }

  Future<void> deleteRuleTemplate(String kind, String name) async {
    _templateKind(kind);
    await customStatement(
      'DELETE FROM rule_templates WHERE kind=? AND name=?',
      [kind, name],
    );
  }

  /// A session is one opened position (including explicit jumps), updated as it
  /// scrolls. The opaque session key prevents creating a row every 500ms.
  Future<void> recordReadingVisit(
    int bookId,
    String session,
    int position, {
    int? chapterOrdinal,
  }) async {
    if (!RegExp(r'^[a-zA-Z0-9:_-]{1,128}$').hasMatch(session)) {
      throw ArgumentError('阅读会话标识无效');
    }
    await transaction(() async {
      final book = await customSelect(
        'SELECT b.kind,CASE WHEN b.kind=\'pdf\' THEN COALESCE(d.pages,0) ELSE b.units END AS units FROM books b LEFT JOIN pdf_documents d ON d.book_id=b.id WHERE b.id=?',
        variables: [Variable(bookId)],
      ).getSingleOrNull();
      final eofImageChapter =
          book != null &&
          book.read<String>('kind') == 'text' &&
          position == book.read<int>('units') &&
          chapterOrdinal != null &&
          (await customSelect(
                '''SELECT 1 FROM chapters c JOIN epub_format f ON f.book_id=c.book_id
            WHERE c.book_id=? AND c.ordinal=? AND c.start=? AND c.end=? LIMIT 1''',
                variables: [
                  Variable(bookId),
                  Variable(chapterOrdinal),
                  Variable(position),
                  Variable(position),
                ],
              ).getSingleOrNull()) !=
              null;
      if (book == null ||
          !['text', 'comic', 'pdf'].contains(book.read<String>('kind')) ||
          position < 0 ||
          (position >= book.read<int>('units') && !eofImageChapter)) {
        throw ArgumentError('阅读位置超出本书原文');
      }
      final old = await customSelect(
        'SELECT book_id FROM reading_visits WHERE session=?',
        variables: [Variable(session)],
      ).getSingleOrNull();
      if (old != null && old.read<int>('book_id') != bookId) {
        throw StateError('阅读会话不能属于另一书籍');
      }
      final now = DateTime.now().toUtc().toIso8601String();
      await customStatement(
        '''INSERT INTO reading_visits(book_id,session,position,chapter_ordinal,created,updated)
        VALUES(?,?,?,?,?,?) ON CONFLICT(session) DO UPDATE SET position=excluded.position,
        chapter_ordinal=excluded.chapter_ordinal,updated=excluded.updated''',
        [bookId, session, position, chapterOrdinal, now, now],
      );
    });
  }

  Future<List<ReadingVisit>> readingVisits({int? bookId, int? before}) async {
    final rows = await customSelect(
      '''SELECT v.*,b.title,CASE WHEN b.kind='pdf' THEN COALESCE(d.pages,0) ELSE b.units END AS units,b.kind FROM reading_visits v JOIN books b ON b.id=v.book_id
      LEFT JOIN pdf_documents d ON d.book_id=b.id
      LEFT JOIN book_library l ON l.book_id=b.id WHERE COALESCE(l.trashed,0)=0
      ${bookId == null ? '' : 'AND v.book_id=?'} ${before == null ? '' : 'AND v.id<?'}
      ORDER BY v.id DESC LIMIT 20''',
      variables: [
        if (bookId != null) Variable(bookId),
        if (before != null) Variable(before),
      ],
    ).get();
    return [
      for (final row in rows)
        ReadingVisit(
          row.read<int>('id'),
          row.read<int>('book_id'),
          row.read<String>('title'),
          row.read<int>('position'),
          row.readNullable<int>('chapter_ordinal'),
          row.read<String>('created'),
          row.read<String>('updated'),
          row.read<int>('units'),
          kind: row.read<String>('kind'),
        ),
    ];
  }

  Future<void> clearReadingVisits(int bookId) =>
      customStatement('DELETE FROM reading_visits WHERE book_id=?', [bookId]);
  Future<void> clearAllReadingVisits() =>
      customStatement('DELETE FROM reading_visits');
}
