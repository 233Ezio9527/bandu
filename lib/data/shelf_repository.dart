import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import 'reader_store.dart';
import 'reading_options.dart';
import '../core/epub_visual_position.dart';
import 'pdf_options.dart';
import 'reader_experience.dart';
import 'comic_options.dart';
import '../core/chapter_pattern.dart';
import '../core/source_fingerprint.dart';
import '../core/draft_write_queue.dart';
import 'generated_cleanup.dart';
import 'library_file_lease.dart';

enum ShelfOrder { manual, title, recent }

const shelfContentTypes = {'novel', 'comic', 'report'};

class ShelfBook {
  const ShelfBook(
    this.book,
    this.group,
    this.tags,
    this.cover,
    this.rank,
    this.trashed, {
    this.author = '',
    // The public argument stays non-private; omitted values follow book.kind.
    String? contentType,
    this.lastRead = 0,
    // ignore: prefer_initializing_formals
  }) : _contentType = contentType;
  final BookEntry book;
  final String group, cover;
  final List<String> tags;
  final double rank;
  final bool trashed;
  final String author;
  final String? _contentType;
  String get contentType =>
      _contentType ?? (book.kind == 'comic' ? 'comic' : 'novel');
  final int lastRead;
}

class ShelfPage {
  const ShelfPage(this.books, this.total);
  final List<ShelfBook> books;
  final int total;
}

class ShelfRepository {
  ShelfRepository(
    this.store,
    this.root, {
    this.beforePurge,
    this.discardGraphCache,
    Future<SourceFingerprint> Function(File)? verifyCleanupOriginal,
  }) : _verifyCleanupOriginal = verifyCleanupOriginal ?? fingerprintLocalFile;
  final ReaderStore store;
  final Directory root;
  final Future<void> Function()? beforePurge;
  final Future<void> Function(int bookId)? discardGraphCache;
  final Future<SourceFingerprint> Function(File) _verifyCleanupOriginal;
  static const _current = '''NOT EXISTS(SELECT 1 FROM book_versions v
    JOIN book_families f ON f.id=v.family_id
    WHERE v.book_id=b.id AND f.current_book_id<>b.id)''';
  static const _select = '''SELECT b.*,COALESCE(m.group_name,'') group_name,
    COALESCE(m.tags,'[]') tags,COALESCE(m.cover,'') cover,
    COALESCE(m.sort_key,-CAST(b.id AS REAL)) rank,COALESCE(m.trashed,0) trashed,
    COALESCE(m.author,'') author,
    COALESCE(m.content_type,CASE WHEN b.kind='comic' THEN 'comic' ELSE 'novel' END) content_type,
    COALESCE(m.last_read,0) last_read
    FROM books b LEFT JOIN book_library m ON m.book_id=b.id''';
  ShelfBook _row(QueryRow r) => ShelfBook(
    BookEntry(
      r.read<int>('id'),
      r.read<String>('title'),
      r.read<String>('path'),
      r.read<int>('units'),
      r.read<int>('blocks'),
      r.read<String>('state'),
      r.read<String>('kind'),
    ),
    r.read<String>('group_name'),
    (jsonDecode(r.read<String>('tags')) as List).cast<String>(),
    r.read<String>('cover'),
    r.read<double>('rank'),
    r.read<int>('trashed') != 0,
    author: r.read<String>('author'),
    contentType: r.read<String>('content_type'),
    lastRead: r.read<int>('last_read'),
  );

  Future<ShelfBook?> byId(int id) async {
    final r = await store
        .customSelect('$_select WHERE b.id=?', variables: [Variable(id)])
        .getSingleOrNull();
    return r == null ? null : _row(r);
  }

  Future<ShelfPage> page({
    String query = '',
    String? group,
    String tag = '',
    bool trash = false,
    int page = 0,
    String? contentType,
    ShelfOrder order = ShelfOrder.manual,
  }) async {
    if (query.length > 200 ||
        tag.length > 30 ||
        page < 0 ||
        contentType != null && !shelfContentTypes.contains(contentType)) {
      throw ArgumentError('查找条件无效');
    }
    final literal = query
        .trim()
        .replaceAll('!', '!!')
        .replaceAll('%', '!%')
        .replaceAll('_', '!_');
    final where =
        '''WHERE $_current AND COALESCE(m.trashed,0)=? ${group == null ? '' : 'AND COALESCE(m.group_name,\'\')=?'}
      ${literal.isEmpty ? '' : "AND (b.title LIKE ? ESCAPE '!' OR COALESCE(m.author,'') LIKE ? ESCAPE '!')"}
      ${contentType == null ? '' : "AND COALESCE(m.content_type,CASE WHEN b.kind='comic' THEN 'comic' ELSE 'novel' END)=?"}
      ${tag.isEmpty ? '' : 'AND EXISTS(SELECT 1 FROM shelf_tags t WHERE t.book_id=b.id AND t.tag=?)'}''';
    final variables = <Variable>[
      Variable(trash ? 1 : 0),
      if (group != null) Variable(group),
      if (literal.isNotEmpty) Variable('%$literal%'),
      if (literal.isNotEmpty) Variable('%$literal%'),
      if (contentType != null) Variable(contentType),
      if (tag.isNotEmpty) Variable(tag),
    ];
    final total =
        (await store
                .customSelect(
                  'SELECT count(*) n FROM books b LEFT JOIN book_library m ON m.book_id=b.id $where',
                  variables: variables,
                )
                .getSingle())
            .read<int>('n');
    final ordering = switch (order) {
      ShelfOrder.manual => 'rank,b.id',
      ShelfOrder.title => 'b.title COLLATE NOCASE,b.id',
      ShelfOrder.recent => 'COALESCE(m.last_read,0) DESC,b.id DESC',
    };
    final rows = await store
        .customSelect(
          '$_select $where ORDER BY $ordering LIMIT 24 OFFSET ?',
          variables: [...variables, Variable(page * 24)],
        )
        .get();
    return ShelfPage(rows.map(_row).toList(), total);
  }

  static List<String> parseTags(String value) {
    final tags = value
        .split(RegExp(r'[,，\n#]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    if (tags.length > 12 || tags.any((s) => s.length > 30)) {
      throw ArgumentError('最多12个标签，每个不超过30字符');
    }
    return tags;
  }

  Future<void> _ensure(int id) => store.ensureShelfMetadata(id);
  Future<List<String>> groups() async =>
      (await store
              .customSelect(
                'SELECT name FROM shelf_groups ORDER BY sort_key,name LIMIT 501',
              )
              .get())
          .map((r) => r.read<String>('name'))
          .toList();
  Future<void> saveGroup(String name, {String? previous}) async {
    name = name.trim();
    if (name.isEmpty || name.length > 30) throw ArgumentError('分组名称为1至30字符');
    await store.transaction(() async {
      final all = await groups();
      if (!all.contains(name) && all.length >= 500) {
        throw StateError('最多500个分组');
      }
      if (previous != null && previous != name && all.contains(name)) {
        throw StateError('分组名称已存在');
      }
      await store.customStatement(
        '''INSERT OR IGNORE INTO shelf_groups(name,sort_key)
        VALUES(?,COALESCE((SELECT sort_key FROM shelf_groups WHERE name=?),
          (SELECT COALESCE(MAX(sort_key),0)+1 FROM shelf_groups)))''',
        [name, previous],
      );
      if (previous != null && previous != name) {
        await store.customStatement(
          'UPDATE book_library SET group_name=? WHERE group_name=?',
          [name, previous],
        );
        await store.customStatement('DELETE FROM shelf_groups WHERE name=?', [
          previous,
        ]);
      }
    });
  }

  Future<void> deleteGroup(String name) => store.transaction(() async {
    await store.customStatement(
      "UPDATE book_library SET group_name='' WHERE group_name=?",
      [name],
    );
    await store.customStatement('DELETE FROM shelf_groups WHERE name=?', [
      name,
    ]);
  });

  Future<void> reorderGroups(List<String> names) => store.transaction(() async {
    final all = await groups();
    if (names.length != all.length ||
        names.toSet().length != all.length ||
        !names.toSet().containsAll(all)) {
      throw ArgumentError('分组排序必须完整且不重复');
    }
    for (var i = 0; i < names.length; i++) {
      await store.customStatement(
        'UPDATE shelf_groups SET sort_key=? WHERE name=?',
        [(i + 1).toDouble(), names[i]],
      );
    }
  });

  Future<void> moveGroup(String name, String target, {bool after = false}) =>
      store.transaction(() async {
        final all = await groups();
        if (!all.contains(name) || !all.contains(target)) {
          throw StateError('分组已不存在');
        }
        if (name == target) return;
        all.remove(name);
        all.insert(all.indexOf(target) + (after ? 1 : 0), name);
        await reorderGroups(all);
      });

  Future<void> touchRead(int id, {int? atMillis}) =>
      store.touchBookRead(id, atMillis: atMillis);

  Future<void> batchEdit(
    List<int> ids, {
    String? group,
    List<String> addTags = const [],
    bool Function()? canCommit,
  }) async {
    final selected = ids.toSet().toList();
    if (selected.isEmpty ||
        selected.length > 10000 ||
        selected.any((id) => id <= 0)) {
      throw ArgumentError('请选择1至10000本书');
    }
    final additions = parseTags(addTags.join(','));
    if (group != null) {
      group = group.trim();
      if (group.length > 30) throw ArgumentError('分组最多30字符');
    }
    await store.transaction(() async {
      _checkCommit(canCommit);
      final changes = <({int id, List<String> tags})>[];
      for (final id in selected) {
        final old = await byId(id);
        if (old == null ||
            old.trashed ||
            !(await store.bookVersion(id)).isCurrent) {
          throw StateError('批量整理仅适用于仍在书架上的当前书籍');
        }
        changes.add((
          id: id,
          tags: parseTags([...old.tags, ...additions].join(',')),
        ));
      }
      _checkCommit(canCommit);
      if (group != null && group.isNotEmpty) await saveGroup(group);
      for (final change in changes) {
        _checkCommit(canCommit);
        await _ensure(change.id);
        await store.customStatement(
          'UPDATE book_library SET tags=?${group == null ? '' : ',group_name=?'} WHERE book_id=?',
          [jsonEncode(change.tags), ?group, change.id],
        );
        await store.customStatement('DELETE FROM shelf_tags WHERE book_id=?', [
          change.id,
        ]);
        for (final tag in change.tags) {
          await store.customStatement('INSERT INTO shelf_tags VALUES(?,?)', [
            change.id,
            tag,
          ]);
        }
      }
      _checkCommit(canCommit);
    });
  }

  Future<void> edit(
    int id, {
    required String title,
    required String group,
    required List<String> tags,
    String? author,
    String? contentType,
    bool Function()? canCommit,
  }) async {
    title = title.trim();
    group = group.trim();
    tags = parseTags(tags.join(','));
    if (title.isEmpty || title.length > 200 || group.length > 30) {
      throw ArgumentError('书名为1至200字符，分组最多30字符');
    }
    await store.transaction(() async {
      _checkCommit(canCommit);
      if (await byId(id) == null) throw StateError('书籍已不存在');
      _checkCommit(canCommit);
      await _ensure(id);
      if (author != null || contentType != null) {
        await store.setShelfMetadata(
          id,
          author: author,
          contentType: contentType,
        );
      }
      if (group.isNotEmpty) await saveGroup(group);
      await store.customStatement('UPDATE books SET title=? WHERE id=?', [
        title,
        id,
      ]);
      await store.customStatement(
        'UPDATE book_library SET group_name=?,tags=? WHERE book_id=?',
        [group, jsonEncode(tags), id],
      );
      await store.customStatement('DELETE FROM shelf_tags WHERE book_id=?', [
        id,
      ]);
      for (final tag in tags) {
        await store.customStatement('INSERT INTO shelf_tags VALUES(?,?)', [
          id,
          tag,
        ]);
      }
      _checkCommit(canCommit);
    });
  }

  Future<void> move(
    int id,
    int target, {
    bool after = false,
  }) => store.transaction(() async {
    if (id == target) return;
    final source = await byId(id), destination = await byId(target);
    if (source == null ||
        destination == null ||
        source.trashed ||
        destination.trashed ||
        !(await store.bookVersion(id)).isCurrent ||
        !(await store.bookVersion(target)).isCurrent) {
      throw StateError('只能排序书架上的书籍');
    }
    final compare = after ? '>' : '<', order = after ? 'ASC' : 'DESC';
    final neighbour = await store
        .customSelect(
          '''$_select WHERE $_current AND COALESCE(m.trashed,0)=0 AND b.id NOT IN (?,?)
      AND (COALESCE(m.sort_key,-CAST(b.id AS REAL)) $compare ? OR
        (COALESCE(m.sort_key,-CAST(b.id AS REAL))=? AND b.id $compare ?))
      ORDER BY rank $order,b.id $order LIMIT 1''',
          variables: [
            Variable(id),
            Variable(target),
            Variable(destination.rank),
            Variable(destination.rank),
            Variable(target),
          ],
        )
        .getSingleOrNull();
    final other = neighbour == null
        ? destination.rank + (after ? 2 : -2)
        : neighbour.read<double>('rank');
    final rank = (destination.rank + other) / 2;
    if (rank == destination.rank || rank == other) {
      await store.customStatement('''INSERT INTO book_library(book_id,sort_key)
        SELECT b.id,ROW_NUMBER() OVER(ORDER BY COALESCE(m.sort_key,-CAST(b.id AS REAL)),b.id)*1024.0
        FROM books b LEFT JOIN book_library m ON m.book_id=b.id WHERE $_current AND COALESCE(m.trashed,0)=0
        ON CONFLICT(book_id) DO UPDATE SET sort_key=excluded.sort_key''');
      await move(id, target, after: after);
      return;
    }
    await _ensure(id);
    await store.customStatement(
      'UPDATE book_library SET sort_key=? WHERE book_id=?',
      [rank, id],
    );
  });
  Future<void> trash(int id, bool value) => store.transaction(() async {
    if (await byId(id) == null) throw StateError('书籍已不存在');
    final family = (await store.bookVersion(id)).familyId;
    await store.customStatement(
      '''INSERT OR IGNORE INTO book_library(book_id,sort_key,content_type)
      SELECT v.book_id,-CAST(v.book_id AS REAL),CASE WHEN b.kind='comic' THEN 'comic' ELSE 'novel' END
      FROM book_versions v JOIN books b ON b.id=v.book_id WHERE v.family_id=?''',
      [family],
    );
    await store.customStatement(
      '''UPDATE book_library SET trashed=?
      WHERE book_id IN (SELECT book_id FROM book_versions WHERE family_id=?)''',
      [value ? 1 : 0, family],
    );
  });
  Future<ReadingOptions> reading(int id) async {
    final row = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    return row == null
        ? const ReadingOptions()
        : ReadingOptions.decode(row.read<String>('config'));
  }

  Future<void> saveReading(int id, ReadingOptions value) async {
    value.validate();
    await _saveOptions(id, value.toJson());
  }

  Future<EpubVisualPosition?> epubVisualPosition(int id) async {
    final options = await _pdfOptions(id);
    return EpubVisualPosition.decode(options['epubVisualPosition']);
  }

  Future<void> saveEpubVisualPosition(
    int id,
    EpubVisualPosition? value, {
    ({int offset, int end})? viewport,
  }) async {
    // An empty map clears an old anchor while preserving unrelated preferences.
    await _saveOptions(id, {
      'epubVisualPosition': value?.toJson() ?? <String, Object>{},
      if (viewport != null)
        'graphViewport': {'offset': viewport.offset, 'end': viewport.end},
    });
  }

  // A saved viewport may extend past the reading bookmark at the top of
  // the screen. Historical read ranges are intersected separately by GraphSource.
  Future<int> graphReadCeiling(BookEntry book) => store.transaction(() async {
    if (book.kind == 'pdf') {
      final ordinal = await pdfPosition(book.id);
      final page = await store.pdfPage(book.id, ordinal);
      if (page == null) return 0;
      final end = (await _pdfOptions(book.id))['graphPageEnd'];
      return end is int ? end.clamp(page.start, page.end) : page.start;
    }
    if (book.kind != 'text') return 0;
    final offset = (await store.readingState(book.id)).offset
        .clamp(0, book.units);
    final viewport = (await _pdfOptions(book.id))['graphViewport'];
    if (viewport case {'offset': int saved, 'end': int end}
        when saved == offset && end >= offset && end <= book.units) {
      return end;
    }
    return offset;
  });

  Future<int> pdfPosition(int id) async {
    return (await pdfAnchor(id)).page;
  }

  Future<Map<dynamic, dynamic>> _pdfOptions(int id) async {
    final row = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    return row == null
        ? const <String, dynamic>{}
        : jsonDecode(row.read<String>('config')) as Map;
  }

  Future<PdfReadingOptions> pdfReading(int id) async {
    final config = await _pdfOptions(id);
    return PdfReadingOptions.fromJson(config['pdfReading'] as Map? ?? {});
  }

  Future<void> savePdfReading(int id, PdfReadingOptions value) async {
    value.validate();
    await _saveOptions(id, {'pdfReading': value.toJson()});
  }

  Future<PdfPosition> pdfAnchor(int id) async {
    final config = await _pdfOptions(id);
    final page = config['pdfPage'] as int? ?? 0;
    final state = await store.pdfIndexState(id);
    final position = PdfPosition.fromJson(
      config['pdfAnchor'] as Map? ?? {'page': page},
    );
    if (position.validFor(state?.pages ?? position.page + 1)) return position;
    return PdfPosition(
      state == null ? (page < 0 ? 0 : page) : page.clamp(0, state.pages - 1),
    );
  }

  Future<void> savePdfPosition(int id, int page) async {
    await savePdfAnchor(id, PdfPosition(page));
  }

  Future<void> savePdfAnchor(
    int id,
    PdfPosition value, {
    int? visibleEnd,
  }) async {
    final row = await store
        .customSelect(
          'SELECT d.pages FROM books b LEFT JOIN pdf_documents d ON d.book_id=b.id WHERE b.id=? AND b.kind=?',
          variables: [Variable(id), const Variable('pdf')],
        )
        .getSingleOrNull();
    if (row == null ||
        !value.validFor(row.readNullable<int>('pages') ?? value.page + 1)) {
      throw ArgumentError('PDF 页码无效');
    }
    await _saveOptions(id, {
      'pdfPage': value.page,
      'pdfAnchor': value.toJson(),
      'graphPageEnd': visibleEnd ?? -1,
    });
  }

  Future<ComicReadingOptions> comicReading(
    int id, {
    required bool android,
  }) async {
    final row = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    final value = row == null
        ? const <String, dynamic>{}
        : jsonDecode(row.read<String>('config')) as Map;
    return ComicReadingOptions.fromJson(
      value['comic'] as Map? ?? const {},
      android: android,
    );
  }

  Future<void> saveComicReading(int id, ComicReadingOptions value) async {
    value.validate();
    await _comicConfig(id, 'comic', value.toJson());
  }

  Future<ComicPosition> comicPosition(int id, int count) async {
    final state = await store.readingState(id);
    final row = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    final config = row == null
        ? const <String, dynamic>{}
        : jsonDecode(row.read<String>('config')) as Map;
    final saved = ComicPosition.fromJson(
      config['comicAnchor'] as Map? ?? const {},
    );
    if (saved.validFor(count) && saved.page == state.offset) return saved;
    return ComicPosition(state.offset.clamp(0, count > 0 ? count - 1 : 0));
  }

  Future<void> saveComicPosition(int id, ComicPosition value) async {
    await store.transaction(() async {
      final row = await store
          .customSelect(
            'SELECT units FROM books WHERE id=? AND kind=?',
            variables: [Variable(id), const Variable('comic')],
          )
          .getSingleOrNull();
      if (row == null || !value.validFor(row.read<int>('units'))) {
        throw ArgumentError('漫画阅读位置无效');
      }
      await store.saveReadingState(id, ReadingState(offset: value.page));
      await _comicConfig(id, 'comicAnchor', value.toJson());
    });
  }

  Future<void> _comicConfig(
    int id,
    String key,
    Map<String, Object> value,
  ) async {
    await store.transaction(() async {
      final book = await store
          .customSelect(
            'SELECT kind FROM books WHERE id=?',
            variables: [Variable(id)],
          )
          .getSingleOrNull();
      if (book?.read<String>('kind') != 'comic') throw StateError('此书不是漫画');
      final row = await store
          .customSelect(
            'SELECT config FROM reading_options WHERE book_id=?',
            variables: [Variable(id)],
          )
          .getSingleOrNull();
      final old = row == null
          ? <String, dynamic>{}
          : jsonDecode(row.read<String>('config')) as Map;
      old[key] = value;
      await store.customStatement(
        'INSERT OR REPLACE INTO reading_options VALUES(?,?)',
        [id, jsonEncode(old)],
      );
    });
  }

  Future<ReaderExperience> experience(int id) async {
    final row = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    return row == null
        ? const ReaderExperience()
        : ReaderExperience.decode(row.read<String>('config'));
  }

  Future<void> saveExperience(int id, ReaderExperience value) async {
    value.validate();
    await _saveOptions(id, {'experience': value.toJson()});
  }

  Future<ChapterRulePreferences> chapterPreferences(int id) async {
    final row = await store
        .customSelect(
          'SELECT config FROM reading_options WHERE book_id=?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    if (row == null) return const ChapterRulePreferences();
    final config = jsonDecode(row.read<String>('config')) as Map;
    return ChapterRulePreferences.fromJson(
      config['chapterRules'] as Map? ?? {},
    );
  }

  Future<void> saveChapterPreferences(
    int id,
    ChapterRulePreferences value,
  ) async {
    value.validate();
    await _saveOptions(id, {'chapterRules': value.toJson()});
  }

  Future<void> recordChapterAssistUsage(int id, int? usage) =>
      store.transaction(() async {
        final row = await store
            .customSelect(
              'SELECT config FROM reading_options WHERE book_id=?',
              variables: [Variable(id)],
            )
            .getSingleOrNull();
        final config = row == null
            ? {}
            : jsonDecode(row.read<String>('config')) as Map;
        final old = config['chapterAssistStats'] as Map? ?? {};
        await _saveOptions(id, {
          'chapterAssistStats': {
            'tasks': (old['tasks'] as int? ?? 0) + 1,
            'knownTokens': (old['knownTokens'] as int? ?? 0) + (usage ?? 0),
            'unknownTasks':
                (old['unknownTasks'] as int? ?? 0) + (usage == null ? 1 : 0),
          },
        });
      });

  Future<void> _saveOptions(int id, Map<String, Object> changes) =>
      store.transaction(() async {
        final row = await store
            .customSelect(
              'SELECT config FROM reading_options WHERE book_id=?',
              variables: [Variable(id)],
            )
            .getSingleOrNull();
        final config = row == null
            ? const ReadingOptions().toJson()
            : Map<String, Object>.from(
                jsonDecode(row.read<String>('config')) as Map,
              );
        await store.customStatement(
          'INSERT OR REPLACE INTO reading_options VALUES(?,?)',
          [
            id,
            jsonEncode({...config, ...changes}),
          ],
        );
      });

  static bool validCover(String name) =>
      RegExp(r'^[1-9][0-9]*-[0-9]+\.png$').hasMatch(name);
  void _checkCommit(bool Function()? canCommit) {
    if (canCommit?.call() == false) {
      throw const FormatException('书库状态已变化，未保存书架更改');
    }
  }

  Future<void> cover(int id, String name, {bool Function()? canCommit}) =>
      store.transaction(() async {
        _checkCommit(canCommit);
        if (name.isNotEmpty && !validCover(name)) throw ArgumentError('封面名称无效');
        final old = await byId(id);
        if (old == null) throw StateError('书籍不存在');
        _checkCommit(canCommit);
        await _ensure(id);
        await store.customStatement(
          'UPDATE book_library SET cover=? WHERE book_id=?',
          [name, id],
        );
        if (old.cover.isNotEmpty && old.cover != name) {
          await _queue('covers/${old.cover}');
        }
        _checkCommit(canCommit);
      });
  Future<void> _queue(String name) => store.customStatement(
    'INSERT OR IGNORE INTO file_cleanup VALUES(?)',
    [name],
  );

  Future<void> purge(int id) async {
    final family = (await store.bookVersion(id)).familyId;
    // Wait outside the write transaction. Page IDs rather than retaining all
    // versions (or their original contents) in memory.
    int? before;
    while (true) {
      final versions = await store.bookVersionPage(id, beforeRevision: before);
      if (versions.isEmpty) break;
      for (final version in versions) {
        await store.waitForPdfIndex(version.bookId);
        await store.waitForRecall(version.bookId);
      }
      before = versions.last.revision;
    }
    await beforePurge?.call();
    // Disposed editors enqueue their last input before SQLite receives it.
    // Settle those writes before deleting their owners, so a late tail cannot
    // recreate purged drafts for a subsequently reused book or note identity.
    await DraftIoQueue.drain(store);
    // A logical book is removed atomically, with the current version last.
    // File cleanup only runs after every version has committed its deletion.
    await store.transaction(() async {
      final live = await store.bookVersion(id);
      if (live.familyId != family) throw StateError('书籍版本关系已变化');
      final untrashed = await store
          .customSelect(
            '''SELECT 1 FROM book_versions v LEFT JOIN book_library m ON m.book_id=v.book_id
        WHERE v.family_id=? AND COALESCE(m.trashed,0)=0 LIMIT 1''',
            variables: [Variable(family)],
          )
          .getSingleOrNull();
      if (untrashed != null) throw StateError('只能永久删除回收站中的书籍及其原文版本');
      while (true) {
        final row = await store
            .customSelect(
              'SELECT book_id FROM book_versions WHERE family_id=? ORDER BY revision LIMIT 1',
              variables: [Variable(family)],
            )
            .getSingleOrNull();
        if (row == null) break;
        await _purgeSource(row.read<int>('book_id'));
      }
    });
    var pending =
        (await store
                .customSelect('SELECT COUNT(*) n FROM file_cleanup')
                .getSingle())
            .read<int>('n');
    while (pending > 0) {
      await cleanup();
      final remaining =
          (await store
                  .customSelect('SELECT COUNT(*) n FROM file_cleanup')
                  .getSingle())
              .read<int>('n');
      // Inaccessible or invalid paths remain queued for explicit retry. Stop
      // when a batch cannot make progress, rather than spinning indefinitely.
      if (remaining >= pending) break;
      pending = remaining;
    }
  }

  Future<void> _purgeSource(int id) async {
    final old = await byId(id);
    if (old == null || !old.trashed) throw StateError('只能永久删除回收站中的原文版本');
    await discardGraphCache?.call(id);
    await store.transaction(() async {
      await store.clearRead(id);
      await store.customStatement(
        "DELETE FROM idea_drafts WHERE name LIKE ? OR name=? OR name IN (SELECT 'reply:'||id FROM ideas WHERE book_id=?) OR name IN (SELECT 'edit:'||id FROM ideas WHERE book_id=?)",
        ['new:$id:%', 'summary:$id', id, id],
      );
      await store.customStatement(
        'DELETE FROM idea_tags WHERE idea_id IN (SELECT id FROM ideas WHERE book_id=?)',
        [id],
      );
      await store.customStatement(
        "DELETE FROM idea_drafts WHERE name IN (SELECT 'summary-edit:'||id FROM idea_runs WHERE book_id=?)",
        [id],
      );
      await store.customStatement(
        'DELETE FROM idea_summary_edits WHERE run_id IN (SELECT id FROM idea_runs WHERE book_id=?)',
        [id],
      );
      await store.customStatement(
        'UPDATE idea_runs SET parent_id=NULL WHERE book_id=?',
        [id],
      );
      await store.customStatement('DELETE FROM idea_runs WHERE book_id=?', [
        id,
      ]);
      await store.customStatement(
        'DELETE FROM idea_revisions WHERE idea_id IN (SELECT id FROM ideas WHERE book_id=?)',
        [id],
      );
      await store.customStatement('DELETE FROM ideas WHERE book_id=?', [id]);
      await store.customStatement(
        'DELETE FROM ai_drafts WHERE topic_id IN (SELECT id FROM ai_explanations WHERE book_id=?)',
        [id],
      );
      await store.customStatement(
        'UPDATE ai_explanations SET parent_id=NULL,reply_to=NULL WHERE book_id=?',
        [id],
      );
      await store.clearAnalysisIndex(id);
      // An explicitly restored copy shares canonical request evidence. Remove
      // this owner's view, retaining the ledger while another owner needs it.
      await store.customStatement(
        '''DELETE FROM ai_usage_attempts
        WHERE book_id IS NULL
        AND id IN (SELECT attempt_id FROM restored_usage_links WHERE book_id=?)
        AND NOT EXISTS (SELECT 1 FROM restored_usage_links l
          WHERE l.attempt_id=ai_usage_attempts.id AND l.book_id<>?)''',
        [id, id],
      );
      await store.customStatement(
        'DELETE FROM restored_usage_links WHERE book_id=?',
        [id],
      );
      await store.customStatement(
        '''UPDATE ai_usage_attempts
        SET book_id=NULL,analysis_job_id=NULL,report_id=NULL
        WHERE book_id=? AND EXISTS (SELECT 1 FROM restored_usage_links l
          WHERE l.attempt_id=ai_usage_attempts.id)''',
        [id],
      );
      for (final table in [
        'ai_explanations',
        'ai_usage_attempts',
        'reports',
        'analysis_jobs',
        'analysis_settings',
        'reading_marks',
        'reading_visits',
        'epub_chapter_documents',
        'epub_chapter_documents_undo',
        'chapter_undo',
        'chapter_undo_meta',
        'quotes',
        'reading_state',
        'chapters',
        'epub_runs',
        'epub_format',
        'markdown_blocks',
        'markdown_assets',
        'original_fingerprints',
        'markdown_format',
        'comic_pages',
        'pdf_pages',
        'page_bookmarks',
        'pdf_documents',
        'companion_settings',
        'reading_extent',
        'reading_options',
        'shelf_tags',
        'book_library',
      ]) {
        await store.customStatement('DELETE FROM $table WHERE book_id=?', [id]);
      }
      await store.customStatement('DELETE FROM blocks WHERE book_id=?', [id]);
      await store.customStatement('DELETE FROM books WHERE id=?', [id]);
      await store.cleanupEmptyBookFamilies();
      final original = p.normalize(p.absolute(old.book.path));
      final originals = p.normalize(p.absolute(p.join(root.path, 'originals')));
      if (p.dirname(original) == originals) {
        final name = p.basename(original);
        await _queue('originals/$name');
        await _queue('originals/.bandu-epub-cache/$name');
        await _queue('originals/.bandu-comic-cache/$name');
      }
      if (old.cover.isNotEmpty) await _queue('covers/${old.cover}');
    });
  }

  Future<void> cleanup() async {
    final files = tryLockLibraryFiles(root);
    if (files == null) return;
    try {
      await _cleanupFiles();
    } finally {
      files.close();
    }
  }

  Future<void> _cleanupFiles() async {
    final counters = GeneratedCleanup(store);
    final rows = await store
        .customSelect('SELECT name FROM file_cleanup LIMIT 100')
        .get();
    for (final row in rows) {
      final name = row.read<String>('name');
      final parts = name.split('/');
      final valid =
          (parts.length == 2 && ['originals', 'covers'].contains(parts.first) ||
              parts.length == 3 &&
                  parts[0] == 'originals' &&
                  [
                    '.bandu-epub-cache',
                    '.bandu-comic-cache',
                  ].contains(parts[1])) &&
          parts.every(
            (s) =>
                s.isNotEmpty &&
                s != '.' &&
                s != '..' &&
                !s.contains(RegExp(r'[\\:]')),
          );
      if (!valid) continue;
      // Resolve aliases and hash potentially large files without holding a
      // writer lock. Any library write during that work invalidates deletion.
      final revision = await counters.revision();
      final target = p.joinAll([root.path, ...parts]);
      try {
        final resolvedRoot = await root.resolveSymbolicLinks();
        var safeParents = true;
        for (var length = 1; length < parts.length; length++) {
          final parent = p.joinAll([root.path, ...parts.take(length)]);
          final kind = await FileSystemEntity.type(parent, followLinks: false);
          if (kind == FileSystemEntityType.notFound) break;
          if (kind != FileSystemEntityType.directory) {
            safeParents = false;
            break;
          }
          final resolved = await Directory(parent).resolveSymbolicLinks();
          if (!p.equals(resolvedRoot, resolved) &&
              !p.isWithin(resolvedRoot, resolved)) {
            safeParents = false;
            break;
          }
        }
        if (!safeParents) continue;
        final original = parts.length == 3
            ? p.join(root.path, 'originals', parts.last)
            : target;
        var sourceReferenced = false;
        SourceFingerprint? removedFingerprint;
        if (parts.first == 'originals') {
          String normalized(String path) {
            final value = p.normalize(p.absolute(path));
            return Platform.isWindows ? value.toLowerCase() : value;
          }

          String? physical;
          if (await FileSystemEntity.type(original, followLinks: false) ==
              FileSystemEntityType.file) {
            physical = normalized(await File(original).resolveSymbolicLinks());
          }
          var cursor = 0;
          while (true) {
            final owners = await store
                .customSelect(
                  '''SELECT b.id,b.path,c.sha256,c.bytes,
              CASE WHEN c.book_id IS NOT NULL AND b.state='ready'
                AND family.current_book_id IS NOT NULL AND family.current_book_id<>b.id
                AND f.sha256=c.sha256 AND f.bytes=c.bytes
                AND b.units=c.units AND b.blocks=c.blocks THEN 1 ELSE 0 END removed
              FROM books b LEFT JOIN removed_sources c ON c.book_id=b.id
              LEFT JOIN original_fingerprints f ON f.book_id=b.id
              LEFT JOIN book_versions v ON v.book_id=b.id
              LEFT JOIN book_families family ON family.id=v.family_id
              WHERE b.id>? ORDER BY b.id LIMIT 100''',
                  variables: [Variable(cursor)],
                )
                .get();
            if (owners.isEmpty) {
              break;
            }
            for (final owner in owners) {
              cursor = owner.read<int>('id');
              final path = owner.read<String>('path');
              var matches = normalized(path) == normalized(original);
              if (!matches && physical != null) {
                try {
                  matches =
                      normalized(await File(path).resolveSymbolicLinks()) ==
                      physical;
                } on FileSystemException {
                  // A missing unrelated original has no alias to this file.
                }
              }
              if (!matches) {
                continue;
              }
              if (owner.read<int>('removed') == 0) {
                sourceReferenced = true;
                continue;
              }
              final fingerprint = SourceFingerprint(
                owner.read<String>('sha256'),
                owner.read<int>('bytes'),
              );
              if (removedFingerprint != null &&
                  removedFingerprint != fingerprint) {
                sourceReferenced = true;
                continue;
              }
              removedFingerprint = fingerprint;
            }
          }
        }
        final referenced = parts.first == 'originals'
            ? null
            : await store
                  .customSelect(
                    'SELECT 1 FROM book_library WHERE cover=? LIMIT 1',
                    variables: [Variable(parts.last)],
                  )
                  .getSingleOrNull();
        if (!sourceReferenced &&
            referenced == null &&
            parts.first == 'originals' &&
            removedFingerprint != null) {
          final kind = await FileSystemEntity.type(
            original,
            followLinks: false,
          );
          if (kind != FileSystemEntityType.notFound) {
            if (kind != FileSystemEntityType.file ||
                await _verifyCleanupOriginal(File(original)) !=
                    removedFingerprint) {
              // Do not delete a file or its cache after somebody replaced the
              // managed path. Keep the intent available for a safe retry.
              continue;
            }
          }
        }
        await store.transaction(() async {
          // BEGIN IMMEDIATE closes the gap between the final ownership proof
          // and unlink. Both same-connection writes and outside commits since
          // the unlocked scan conservatively leave this intent for a retry.
          if (await counters.revision() != revision) {
            return;
          }
          if (!sourceReferenced && referenced == null) {
            final type = await FileSystemEntity.type(
              target,
              followLinks: false,
            );
            if (type == FileSystemEntityType.link) {
              await Link(target).delete();
            } else if (type == FileSystemEntityType.file) {
              await File(target).delete();
            } else if (type == FileSystemEntityType.directory &&
                parts.length == 3) {
              await Directory(target).delete(recursive: true);
            } else if (type != FileSystemEntityType.notFound) {
              return;
            }
          }
          // A shared file stays. Its final owner's future purge will enqueue
          // a new intent, so this already-reviewed shared intent can finish.
          await store.customStatement('DELETE FROM file_cleanup WHERE name=?', [
            name,
          ]);
        });
      } catch (_) {
        /* Retain the queue entry for the next explicit cleanup. */
      }
    }
  }
}
