import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../core/source_fingerprint.dart';
import 'content_removal_schema.dart';
import 'generated_cleanup.dart';
import 'reader_store.dart';
import 'shelf_repository.dart';

typedef SourceCleanupProgress = void Function(
  String section,
  int done,
  int total,
);

class SourceCleanupEntry {
  const SourceCleanupEntry({
    required this.bookId,
    required this.title,
    required this.revision,
    required this.originalBytes,
    required this.units,
    required this.blocks,
    required this.removed,
  });
  final int bookId, revision, originalBytes, units, blocks;
  final String title;
  final bool removed;
}

class SourceCleanupPage {
  const SourceCleanupPage(this.entries, this.hasMore);
  final List<SourceCleanupEntry> entries;
  final bool hasMore;
}

class SourceCleanupPreview {
  const SourceCleanupPreview._(
    this.entry,
    this.references,
    this.canonicalBytes,
    this.signature,
    this.sharedOriginal,
    this._revision,
    this._path,
    this._fingerprint,
    this._owner,
  );
  final SourceCleanupEntry entry;
  final Map<String, int> references;

  /// Logical encoded payload size, not SQLite file shrinkage or process RAM.
  final int canonicalBytes;
  final String signature;
  final CleanupDatabaseRevision _revision;
  final String _path;
  final SourceFingerprint _fingerprint;
  final Object _owner;
  final bool sharedOriginal;
  int get exclusiveOriginalBytes => sharedOriginal ? 0 : entry.originalBytes;
  int get sharedOriginalBytes => sharedOriginal ? entry.originalBytes : 0;
}

class SourceCleanupReceipt {
  const SourceCleanupReceipt(
    this.bookId,
    this.originalBytes,
    this.canonicalBytes,
    this.filesPending,
  );
  final int bookId, originalBytes, canonicalBytes;

  /// SQL has committed; an original or cache is awaiting safe queue retry.
  final bool filesPending;
}

/// Removes a reviewed, verified historical source without changing any source
/// IDs, user records, read evidence, generated history or historical API usage.
class SourceCleanup {
  SourceCleanup(this.store, this.root, {bool Function()? available})
    : available = available ?? (() => true),
      _counters = GeneratedCleanup(store);
  final ReaderStore store;
  final Directory root;
  final bool Function() available;
  final GeneratedCleanup _counters;
  final Object _identity = Object();
  static const metadataLimit = 1024000;

  void _active(bool Function()? cancelled) {
    if (!available() || (cancelled?.call() ?? false)) {
      throw StateError('旧来源清理已取消或应用已离开前台');
    }
  }

  SourceCleanupEntry _entry(QueryRow row) => SourceCleanupEntry(
    bookId: row.read<int>('id'),
    title: row.read<String>('title'),
    revision: row.read<int>('revision'),
    originalBytes: row.readNullable<int>('bytes') ?? 0,
    units: row.read<int>('units'),
    blocks: row.read<int>('blocks'),
    removed: row.read<int>('removed') != 0,
  );

  static const _select =
      '''SELECT b.id,b.path,b.title,b.state,b.kind,b.units,b.blocks,
    v.revision,v.family_id,family.current_book_id,f.bytes,f.sha256,f.format,
    CASE WHEN c.book_id IS NULL THEN 0 ELSE 1 END removed
    FROM books b JOIN book_versions v ON v.book_id=b.id
    JOIN book_families family ON family.id=v.family_id
    LEFT JOIN original_fingerprints f ON f.book_id=b.id
    LEFT JOIN removed_sources c ON c.book_id=b.id''';

  Future<SourceCleanupPage> page(
    int bookId, {
    int? beforeRevision,
    int limit = 20,
  }) async {
    if (bookId < 1 ||
        limit < 1 ||
        limit > 50 ||
        (beforeRevision != null && beforeRevision < 1)) {
      throw ArgumentError('旧来源分页参数无效');
    }
    final family = await store.bookVersion(bookId);
    final rows = await store
        .customSelect(
          '''$_select WHERE v.family_id=? AND family.current_book_id<>b.id
      ${beforeRevision == null ? '' : 'AND v.revision<?'}
      ORDER BY v.revision DESC LIMIT ?''',
          variables: [
            Variable(family.familyId),
            if (beforeRevision != null) Variable(beforeRevision),
            Variable(limit + 1),
          ],
        )
        .get();
    return SourceCleanupPage(
      List.unmodifiable(rows.take(limit).map(_entry)),
      rows.length > limit,
    );
  }

  Future<QueryRow> _old(int bookId) async {
    final row = await store
        .customSelect('$_select WHERE b.id=?', variables: [Variable(bookId)])
        .getSingleOrNull();
    if (row == null ||
        row.readNullable<int>('current_book_id') == null ||
        row.read<int>('current_book_id') == bookId ||
        row.read<String>('state') != 'ready' ||
        row.read<int>('removed') != 0 ||
        row.readNullable<String>('sha256') == null ||
        row.readNullable<int>('bytes') == null ||
        row.readNullable<String>('format') !=
            sourceFormatForName(row.read<String>('path'))) {
      throw StateError('只能清理已核验、尚未清理的非当前原文版本');
    }
    return row;
  }

  Future<bool> _verify(
    QueryRow row,
    bool Function()? cancelled,
    SourceCleanupProgress? onProgress,
  ) async {
    _active(cancelled);
    final logical = p.normalize(p.absolute(p.join(root.path, 'originals'))),
        path = p.normalize(p.absolute(row.read<String>('path')));
    if (p.dirname(path) != logical ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file ||
        await FileSystemEntity.type(logical, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw StateError('旧原文件不在托管原书目录内，或文件已缺失');
    }
    final resolvedRoot = await root.resolveSymbolicLinks(),
        resolvedOriginals = await Directory(logical).resolveSymbolicLinks(),
        resolved = await File(path).resolveSymbolicLinks();
    if (!p.isWithin(resolvedRoot, resolvedOriginals) ||
        !p.isWithin(resolvedOriginals, resolved)) {
      throw StateError('旧原文件路径越出托管书库，未清理');
    }
    // Check aliases as well as identical textual paths. A separate book that
    // still relies on this file must not lose its source, including in trash.
    var cursor = 0;
    var shared = false;
    while (true) {
      _active(cancelled);
      final rows = await store
          .customSelect(
            '''SELECT b.id,b.path FROM books b LEFT JOIN removed_sources c ON c.book_id=b.id
        WHERE b.id>? AND b.id<>? AND c.book_id IS NULL ORDER BY b.id LIMIT 100''',
            variables: [Variable(cursor), Variable(row.read<int>('id'))],
          )
          .get();
      if (rows.isEmpty) {
        break;
      }
      for (final candidate in rows) {
        cursor = candidate.read<int>('id');
        final other = candidate.read<String>('path');
        if (p.equals(p.normalize(p.absolute(other)), path)) {
          shared = true;
          continue;
        }
        try {
          if (p.equals(await File(other).resolveSymbolicLinks(), resolved)) {
            shared = true;
          }
        } on FileSystemException {
          // A missing unrelated source grants no reference to this file.
        }
      }
    }
    final expected = SourceFingerprint(
      row.read<String>('sha256'),
      row.read<int>('bytes'),
    );
    final actual = await fingerprintLocalFile(
      File(path),
      cancelled: () => !available() || (cancelled?.call() ?? false),
      onProgress: (bytes) => onProgress?.call('核验旧原文件', bytes, expected.bytes),
    );
    _active(cancelled);
    if (actual != expected) {
      throw StateError('旧原文件已被替换或内容与指纹不一致，未清理');
    }
    return shared;
  }

  Object? _decode(String raw) {
    var depth = 0, quoted = false, escaped = false;
    for (final code in raw.codeUnits) {
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (code == 92) {
          escaped = true;
        } else if (code == 34) {
          quoted = false;
        }
      } else if (code == 34) {
        quoted = true;
      } else if (code == 91 || code == 123) {
        if (++depth > 32) {
          throw StateError('来源引用元数据嵌套过深，未清理');
        }
      } else if (code == 93 || code == 125) {
        depth--;
      }
    }
    try {
      return jsonDecode(raw);
    } on FormatException {
      throw StateError('来源引用元数据无法核验，未清理');
    }
  }

  bool _references(Object? value, int bookId) {
    if (value is Map) {
      if (value['bookId'] == bookId || value['book'] == bookId) {
        return true;
      }
      return value.values.any((part) => _references(part, bookId));
    }
    return value is List && value.any((part) => _references(part, bookId));
  }

  Future<Map<String, int>> _referencesFor(
    int bookId,
    CleanupDatabaseRevision revision,
    bool Function()? cancelled,
    SourceCleanupProgress? onProgress,
  ) async {
    final counts = <String, int>{};
    const direct = {
      'explanations': 'SELECT count(*) n FROM ai_explanations WHERE book_id=?',
      'analysisOutputs': 'SELECT count(*) n FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id WHERE j.book_id=?',
      'reports': 'SELECT count(*) n FROM reports WHERE book_id=?',
      'quotes': 'SELECT count(*) n FROM quotes WHERE book_id=?',
      'readingMarks': 'SELECT count(*) n FROM reading_marks WHERE book_id=?',
      'pageBookmarks': 'SELECT count(*) n FROM page_bookmarks WHERE book_id=?',
      'chapters': 'SELECT count(*) n FROM chapters WHERE book_id=?',
    };
    for (final query in direct.entries) {
      _active(cancelled);
      counts[query.key] =
          (await store
                  .customSelect(query.value, variables: [Variable(bookId)])
                  .getSingle())
              .read<int>('n');
    }
    // Four bounded JSON records at once, no generated or personal body reads.
    final scans =
        <
          ({String key, String table, String join, String owner, String column})
        >[
          (
            key: 'ideas',
            table: 'ideas',
            join: '',
            owner: 't.book_id',
            column: 'attachments',
          ),
          (
            key: 'ideaRevisions',
            table: 'idea_revisions',
            join: 'JOIN ideas i ON i.id=t.idea_id',
            owner: 'i.book_id',
            column: 'context',
          ),
          (
            key: 'ideaRuns',
            table: 'idea_runs',
            join: '',
            owner: 't.book_id',
            column: 'snapshot',
          ),
        ];
    for (final scan in scans) {
      var cursor = 0, count = 0;
      while (true) {
        _active(cancelled);
        if (await _counters.revision() != revision) {
          throw StateError('引用在预览期间发生变化，请重新预览');
        }
        final rows = await store
            .customSelect(
              '''SELECT t.id,${scan.owner} owner,
          CASE WHEN typeof(t.${scan.column})='text' AND octet_length(t.${scan.column})<=$metadataLimit THEN t.${scan.column} ELSE NULL END metadata
          FROM ${scan.table} t ${scan.join} WHERE t.id>? ORDER BY t.id LIMIT 4''',
              variables: [Variable(cursor)],
            )
            .get();
        if (rows.isEmpty) {
          break;
        }
        for (final row in rows) {
          cursor = row.read<int>('id');
          final raw = row.readNullable<String>('metadata');
          if (raw == null) {
            throw StateError('来源引用元数据过大或类型无效，未清理');
          }
          final decoded = raw.isEmpty ? null : _decode(raw);
          if (row.read<int>('owner') == bookId ||
              _references(decoded, bookId)) {
            count++;
          }
        }
        onProgress?.call('核对保留引用', cursor, 0);
      }
      counts[scan.key] = count;
    }
    var last = '', drafts = 0;
    while (true) {
      _active(cancelled);
      if (await _counters.revision() != revision) {
        throw StateError('草稿在预览期间发生变化，请重新预览');
      }
      final rows = await store
          .customSelect(
            '''SELECT name,CASE WHEN name NOT LIKE 'new:%' AND name NOT LIKE 'summary:%' AND name NOT LIKE 'edit:%' THEN '{}'
          WHEN typeof(body)='text' AND octet_length(body)<=$metadataLimit THEN body ELSE NULL END metadata,
        CASE WHEN name LIKE 'new:'||?||':%' OR name='summary:'||?
          OR name IN (SELECT 'reply:'||id FROM ideas WHERE book_id=?)
          OR name IN (SELECT 'edit:'||id FROM ideas WHERE book_id=?)
          OR name IN (SELECT 'summary-edit:'||id FROM idea_runs WHERE book_id=?) THEN 1 ELSE 0 END owner
        FROM idea_drafts WHERE name>? ORDER BY name LIMIT 4''',
            variables: [
              Variable(bookId),
              Variable(bookId),
              Variable(bookId),
              Variable(bookId),
              Variable(bookId),
              Variable(last),
            ],
          )
          .get();
      if (rows.isEmpty) {
        break;
      }
      for (final row in rows) {
        last = row.read<String>('name');
        final raw = row.readNullable<String>('metadata');
        if (raw == null) {
          throw StateError('来源草稿元数据过大或类型无效，未清理');
        }
        // Composition, summary and typed note-edit drafts contain source
        // metadata. Plain reply and summary-edit text remains opaque.
        final structured =
            last.startsWith('new:') ||
            last.startsWith('summary:') ||
            last.startsWith('edit:');
        final decoded = structured && raw.trimLeft().startsWith('{')
            ? _decode(raw)
            : null;
        if (row.read<int>('owner') != 0 || _references(decoded, bookId)) {
          drafts++;
        }
      }
      onProgress?.call('核对保留草稿', drafts, 0);
    }
    counts['drafts'] =
        drafts +
        (await store
                .customSelect(
                  'SELECT count(*) n FROM ai_drafts d JOIN ai_explanations e ON e.id=d.topic_id WHERE e.book_id=?',
                  variables: [Variable(bookId)],
                )
                .getSingle())
            .read<int>('n');
    return counts;
  }

  Future<int> _canonicalBytes(int bookId, bool Function()? cancelled) async {
    var total = 0;
    for (final table in removedSourcePayloadTables) {
      _active(cancelled);
      final columns = await store
          .customSelect('PRAGMA table_info($table)')
          .get();
      final text = columns
          .where(
            (row) => [
              'TEXT',
              'BLOB',
            ].contains(row.read<String>('type').toUpperCase()),
          )
          .map(
            (row) => 'COALESCE(octet_length("${row.read<String>('name')}"),0)',
          )
          .toList();
      if (text.isNotEmpty) {
        total +=
            (await store
                    .customSelect(
                      'SELECT COALESCE(SUM(${text.join('+')}),0) n FROM $table WHERE book_id=?',
                      variables: [Variable(bookId)],
                    )
                    .getSingle())
                .read<int>('n');
      }
    }
    return total;
  }

  Future<SourceCleanupPreview> inspect(
    int oldBookId, {
    bool Function()? cancelled,
    SourceCleanupProgress? onProgress,
  }) async {
    _active(cancelled);
    await store.waitForSourceCleanup(
      oldBookId,
      cancelled: () => !available() || (cancelled?.call() ?? false),
    );
    final revision = await _counters.revision(), row = await _old(oldBookId);
    final shared = await _verify(row, cancelled, onProgress);
    final references = await _referencesFor(
          oldBookId,
          revision,
          cancelled,
          onProgress,
        ),
        canonical = await _canonicalBytes(oldBookId, cancelled);
    _active(cancelled);
    if (await _counters.revision() != revision) {
      throw StateError('资料在预览期间发生变化，请重新预览');
    }
    final entry = _entry(row),
        path = row.read<String>('path'),
        fingerprint = SourceFingerprint(
          row.read<String>('sha256'),
          row.read<int>('bytes'),
        );
    final signature = sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'book': oldBookId,
              'revision': entry.revision,
              'path': path,
              'sha256': fingerprint.sha256,
              'bytes': fingerprint.bytes,
              'units': entry.units,
              'blocks': entry.blocks,
              'references': references,
              'sharedOriginal': shared,
              'canonicalBytes': canonical,
              'database': [
                revision.totalChanges,
                revision.dataVersion,
                revision.schemaVersion,
              ],
            }),
          ),
        )
        .toString();
    return SourceCleanupPreview._(
      entry,
      Map.unmodifiable(references),
      canonical,
      signature,
      shared,
      revision,
      path,
      fingerprint,
      _identity,
    );
  }

  Future<SourceCleanupReceipt> commit(
    SourceCleanupPreview preview, {
    bool Function()? cancelled,
    SourceCleanupProgress? onProgress,
  }) async {
    _active(cancelled);
    if (!identical(preview._owner, _identity) ||
        await _counters.revision() != preview._revision) {
      throw StateError('旧来源清理预览已失效，请重新核对影响');
    }
    final id = preview.entry.bookId;
    await store.waitForSourceCleanup(
      id,
      cancelled: () => !available() || (cancelled?.call() ?? false),
    );
    final row = await _old(id);
    final shared = await _verify(row, cancelled, onProgress);
    if (shared != preview.sharedOriginal) {
      throw StateError('原文件共享情况已变化，请重新预览可释放空间');
    }
    _active(cancelled);
    await store.transaction(() async {
      _active(cancelled);
      if (await _counters.revision() != preview._revision) {
        throw StateError('数据在确认后发生变化，请重新预览');
      }
      final current = await _old(id);
      if (current.read<String>('path') != preview._path ||
          current.read<String>('sha256') != preview._fingerprint.sha256 ||
          current.read<int>('bytes') != preview._fingerprint.bytes ||
          current.read<int>('units') != preview.entry.units ||
          current.read<int>('blocks') != preview.entry.blocks) {
        throw StateError('旧来源身份已变化，未清理');
      }
      final busy = await store.customSelect(
        '''SELECT 1 FROM ai_explanations WHERE status IN ('queued','running')
        UNION ALL SELECT 1 FROM idea_runs WHERE status='running'
        UNION ALL SELECT 1 FROM analysis_jobs WHERE status IN ('preparing','running')
        UNION ALL SELECT 1 FROM analysis_outputs WHERE status='running'
        UNION ALL SELECT 1 FROM reports WHERE status IN ('preparing','running')
        UNION ALL SELECT 1 FROM report_versions WHERE status='running' LIMIT 1''',
      ).getSingleOrNull();
      if (busy != null) {
        throw StateError('请先完成或停止所有 AI、解析和报告任务再清理旧来源');
      }
      await store.clearSourcePayload(
        id,
        checkCancelled: () => _active(cancelled),
      );
      _active(cancelled);
      onProgress?.call('提交旧来源清理', 1, 2);
      _active(cancelled);
      await store.customStatement(
        'INSERT INTO removed_sources VALUES(?,?,?,?,?,?)',
        [
          id,
          preview._fingerprint.sha256,
          preview._fingerprint.bytes,
          preview.entry.units,
          preview.entry.blocks,
          DateTime.now().toUtc().toIso8601String(),
        ],
      );
      final name = p.basename(preview._path);
      for (final path in [
        'originals/$name',
        'originals/.bandu-epub-cache/$name',
        'originals/.bandu-comic-cache/$name',
      ]) {
        await store.customStatement(
          'INSERT OR IGNORE INTO file_cleanup VALUES(?)',
          [path],
        );
      }
      _active(cancelled);
    });
    store.notifySourceRemovals({id});
    // Cancellation no longer means rollback after a successful SQL commit.
    // The file queue is conservative and keeps entries that cannot be verified.
    await ShelfRepository(store, root).cleanup();
    final name = p.basename(preview._path);
    final pending =
        await store
            .customSelect(
              'SELECT 1 FROM file_cleanup WHERE name IN (?,?,?) LIMIT 1',
              variables: [
                Variable('originals/$name'),
                Variable('originals/.bandu-epub-cache/$name'),
                Variable('originals/.bandu-comic-cache/$name'),
              ],
            )
            .getSingleOrNull() !=
        null;
    onProgress?.call('旧来源清理已提交', 2, 2);
    return SourceCleanupReceipt(
      id,
      preview.exclusiveOriginalBytes,
      preview.canonicalBytes,
      pending,
    );
  }
}
