import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';

class GraphScope {
  const GraphScope._(
    this.bookId,
    this.ceiling,
    this.identity,
    this.readUnits,
    this.visibilityKey,
    this._generation,
  );
  final int bookId, ceiling, readUnits, _generation;
  final String identity, visibilityKey;
}

class GraphChunk {
  GraphChunk._(String identity, this.source)
    : id = sha256
          .convert(
            utf8.encode(
              jsonEncode([identity, source.start, source.end, source.text]),
            ),
          )
          .toString();
  final SourceSelection source;
  final String id;
  int get start => source.start;
  int get end => source.end;
  String get text => source.text;
}

class GraphCachedFragment {
  const GraphCachedFragment(this.chunk, this.payload);
  final GraphChunk chunk;
  final Map<String, dynamic> payload;
}

/// Cache one response per contiguous, actually read source excerpt. Never
/// persist a second copy of the input chunk. Rejoin citations to the book.
class GraphSource {
  GraphSource(this.store, this.libraryRoot);
  final ReaderStore store;
  final Directory libraryRoot;
  static const maxUnits = 2048;
  static const _maxPayloadBytes = 256 * 1024;
  // A first request can be in flight before the cache file exists. Invalidate
  // its token on purge without creating a sidecar solely for a tombstone.
  static final _uncreatedEpochs = Expando<Map<int, int>>();
  sql.Database? _database;
  bool _closed = false;
  String get _path => p.join(libraryRoot.path, 'graph-cache', 'graph.sqlite');

  sql.Database? _db({required bool create}) {
    if (_closed) throw StateError('图谱缓存已关闭');
    if (_database != null) return _database;
    final file = File(_path);
    if (!create && !file.existsSync()) return null;
    file.parent.createSync(recursive: true);
    final db = sql.sqlite3.open(_path);
    try {
      db.execute('PRAGMA busy_timeout=5000');
      db.execute('PRAGMA secure_delete=ON');
      db.execute('''CREATE TABLE IF NOT EXISTS fragments (
        book INTEGER NOT NULL, identity TEXT NOT NULL, start INTEGER NOT NULL,
        end INTEGER NOT NULL, digest TEXT NOT NULL, payload TEXT NOT NULL,
        PRIMARY KEY (book,identity,start,end DESC)) WITHOUT ROWID''');
      db.execute('''CREATE TABLE IF NOT EXISTS generations (
        book INTEGER PRIMARY KEY, generation INTEGER NOT NULL)''');
      return _database = db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  int _generation(int book) {
    final rows = _db(create: false)
        ?.select('SELECT generation FROM generations WHERE book=?', [book]);
    final persisted = rows == null || rows.isEmpty
        ? 0
        : rows.first['generation'] as int;
    return persisted + (_uncreatedEpochs[store]?[book] ?? 0);
  }

  Future<void> close() async {
    _closed = true;
    _database?.close();
    _database = null;
  }

  Future<void> purge(int bookId) async {
    final db = _db(create: false);
    if (db == null) {
      final epochs = _uncreatedEpochs[store] ??= {};
      epochs.update(bookId, (n) => n + 1, ifAbsent: () => 1);
      return;
    }
    db.execute('BEGIN IMMEDIATE');
    try {
      db.execute('DELETE FROM fragments WHERE book=?', [bookId]);
      db.execute(
        '''INSERT INTO generations VALUES(?,1) ON CONFLICT(book)
        DO UPDATE SET generation=generation+1''',
        [bookId],
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<({String identity, int units})> _version(int book) async {
    await store.requireSourceAvailable(book);
    final version = await store.bookVersion(book);
    final row = await store
        .customSelect(
          '''
      SELECT b.units,b.kind FROM books b LEFT JOIN book_library m ON m.book_id=b.id
      JOIN books family_book ON family_book.id=?
      LEFT JOIN book_library current_meta ON current_meta.book_id=family_book.id
      WHERE b.id=? AND b.state='ready' AND COALESCE(m.trashed,0)=0
      AND b.kind IN ('text','pdf') AND family_book.kind IN ('text','pdf')
      AND COALESCE(current_meta.trashed,0)=0 AND COALESCE(current_meta.content_type,'novel')='novel'
      ''',
          variables: [Variable(version.currentBookId), Variable(book)],
        )
        .getSingleOrNull();
    if (row == null) throw StateError('这本书没有可用于图谱的小说原文');
    final fingerprint = await store.originalFingerprint(book);
    final policy = await store.filterPolicy(book);
    final kind = row.read<String>('kind');
    final index = kind == 'pdf' ? await store.pdfIndexState(book) : null;
    final identity = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'relationship-graph-1',
              book,
              version.familyId,
              version.revision,
              version.created,
              kind,
              fingerprint?.fingerprint.sha256,
              index?.algorithm,
              policy.version,
            ]),
          ),
        )
        .toString();
    return (identity: identity, units: row.read<int>('units'));
  }

  /// [ceiling] is a UTF-16 source end, exclusive, at the current reading
  /// position. Historical progress or the book's total length is not a ceiling.
  Future<GraphScope> scope(int bookId, int ceiling) =>
      store.transaction(() async {
        final version = await _version(bookId);
        final end = ceiling.clamp(0, version.units);
        final generation = _generation(bookId);
        var readUnits = 0;
        Stream<List<int>> evidence() async* {
          yield utf8.encode('${version.identity}:$end:$generation;');
          await for (final range in _ranges(bookId, end)) {
            readUnits += range.end - range.start;
            yield ascii.encode('${range.start}:${range.end};');
          }
        }

        final visibility = await sha256.bind(evidence()).single;
        return GraphScope._(
          bookId,
          end,
          version.identity,
          readUnits,
          visibility.toString(),
          generation,
        );
      });

  Future<void> _check(GraphScope scope) async {
    if (_closed ||
        (await _version(scope.bookId)).identity != scope.identity ||
        _generation(scope.bookId) != scope._generation) {
      throw StateError('图谱对应的原文或过滤规则已更新，请重新打开');
    }
  }

  Stream<SourceRange> ranges(GraphScope scope) async* {
    await _check(scope);
    yield* _ranges(scope.bookId, scope.ceiling);
  }

  Stream<SourceRange> _ranges(int bookId, int ceiling) async* {
    int after = -1;
    while (after < ceiling) {
      final rows = await store
          .customSelect(
            '''
        SELECT start,end FROM read_ranges WHERE book_id=? AND start>? AND start<?
        ORDER BY start LIMIT 128''',
            variables: [Variable(bookId), Variable(after), Variable(ceiling)],
          )
          .get();
      if (rows.isEmpty) return;
      for (final row in rows) {
        after = row.read<int>('start');
        final end = math.min(ceiling, row.read<int>('end'));
        if (end > after) yield SourceRange(after, end);
      }
      if (rows.length < 128) return;
    }
  }

  /// Revalidates actual stable read marks, the active filter policy, images,
  /// and the canonical UTF-16 units before a request or a cached display.
  Future<GraphChunk?> _canonical(GraphScope scope, int start, int end) async {
    if (start < 0 ||
        end > scope.ceiling ||
        end <= start ||
        end - start > maxUnits) {
      return null;
    }
    final range = SourceRange(start, end);
    if (!coversRange(await store.readRanges(scope.bookId, start, end), range)) {
      return null;
    }
    if (!await store.permitsSource(
      scope.bookId,
      range,
      visible: const [],
      position: scope.ceiling,
    )) {
      return null;
    }
    final source = await store.selection(scope.bookId, start, end);
    if (source.hidden.isNotEmpty ||
        source.text.trim().isEmpty ||
        _low(source.text.codeUnitAt(0)) ||
        _high(source.text.codeUnitAt(source.text.length - 1))) {
      return null;
    }
    return GraphChunk._(scope.identity, source);
  }

  Future<bool> permits(GraphScope scope, GraphChunk chunk) =>
      store.transaction(() async {
        await _check(scope);
        if (scope.bookId != chunk.source.bookId) return false;
        return (await _canonical(scope, chunk.start, chunk.end))?.id ==
                chunk.id &&
            _generation(scope.bookId) == scope._generation;
      });

  static final _sentenceEnd = RegExp(r'(?:[。！？!?\n]|\.(?=\s))[”’」』）)》]*');
  static bool _high(int unit) => unit >= 0xd800 && unit <= 0xdbff;
  static bool _low(int unit) => unit >= 0xdc00 && unit <= 0xdfff;

  Future<GraphCachedFragment?> _read(GraphScope scope, sql.Row row) =>
      store.transaction(() async {
        await _check(scope);
        final chunk = await _canonical(
          scope,
          row['start'] as int,
          row['end'] as int,
        );
        if (chunk == null ||
            chunk.id != row['digest'] ||
            _generation(scope.bookId) != scope._generation) {
          return null;
        }
        final raw = row['payload'];
        if (raw is! String || raw.length > _maxPayloadBytes) return null;
        try {
          final data = jsonDecode(raw);
          return data is Map<String, dynamic>
              ? GraphCachedFragment(chunk, data)
              : null;
        } on FormatException {
          return null;
        }
      });

  /// For a given start, prefer the longest still-visible response. A rewind
  /// may have created a shorter prefix response while a longer one was hidden.
  sql.Row? _next(GraphScope scope, int from, int end) {
    final rows = _db(create: false)?.select(
      '''
      SELECT start,end,digest,CASE WHEN length(CAST(payload AS BLOB))<=? THEN payload END AS payload
      FROM fragments WHERE book=? AND identity=?
      AND start>=? AND start<? AND end<=? ORDER BY start,end DESC LIMIT 1''',
      [_maxPayloadBytes, scope.bookId, scope.identity, from, end, end],
    );
    return rows == null || rows.isEmpty ? null : rows.first;
  }

  Stream<GraphCachedFragment> fragments(GraphScope scope) async* {
    await for (final range in ranges(scope)) {
      var cursor = range.start;
      while (cursor < range.end) {
        final row = _next(scope, cursor, range.end);
        if (row == null) break;
        final fragment = await _read(scope, row);
        cursor = fragment?.chunk.end ?? (row['start'] as int) + 1;
        if (fragment != null) yield fragment;
      }
    }
  }

  Stream<GraphChunk> missing(GraphScope scope) async* {
    await for (final range in ranges(scope)) {
      var cursor = range.start;
      while (cursor < range.end) {
        final row = _next(scope, cursor, range.end);
        if (row != null &&
            row['start'] == cursor &&
            await _read(scope, row) != null) {
          cursor = row['end'] as int;
          continue;
        }
        final next = row?['start'] as int?;
        final gapEnd = next != null && next > cursor ? next : range.end;
        final limit = math.min(cursor + maxUnits, gapEnd);
        final source = await store.selection(scope.bookId, cursor, limit);
        var end = limit;
        // Favor a natural sentence end in the final quarter of a full chunk.
        // Keep closing quotes with their sentence and preserve absolute offsets.
        if (limit < gapEnd) {
          final match = _sentenceEnd
              .allMatches(source.text, maxUnits * 3 ~/ 4)
              .lastOrNull;
          if (match != null) end = cursor + match.end;
        }
        // Keep surrogate pairs intact when the length cap splits a character.
        if (end < range.end &&
            end - cursor > 1 &&
            _high(source.text.codeUnitAt(end - cursor - 1))) {
          end--;
        }
        final hidden = [
          ...source.hidden,
          ...await store.imageRanges(scope.bookId, cursor, end),
        ];
        for (final part in subtractRanges([SourceRange(cursor, end)], hidden)) {
          var a = part.start, z = part.end;
          if (_low(source.text.codeUnitAt(a - cursor))) a++;
          if (z > a && _high(source.text.codeUnitAt(z - cursor - 1))) z--;
          if (z <= a) continue;
          final chunk = GraphChunk._(
            scope.identity,
            SourceSelection(
              scope.bookId,
              a,
              z,
              source.text.substring(a - cursor, z - cursor),
            ),
          );
          if (chunk.text.trim().isNotEmpty && await permits(scope, chunk)) {
            yield chunk;
          }
        }
        cursor = end;
      }
    }
  }

  Future<void> save(
    GraphScope scope,
    GraphChunk chunk,
    Map<String, dynamic> payload,
  ) async {
    if (!await permits(scope, chunk)) throw StateError('这段原文已不在当前已读范围内');
    final raw = jsonEncode(payload);
    if (utf8.encode(raw).length > _maxPayloadBytes) {
      throw const FormatException('单段图谱结果过大');
    }
    final db = _db(create: true)!;
    db.execute('BEGIN IMMEDIATE');
    try {
      if (_generation(scope.bookId) != scope._generation) {
        throw StateError('这本书的图谱已清理');
      }
      db.execute(
        '''INSERT OR REPLACE INTO fragments(book,identity,start,end,digest,payload)
        VALUES(?,?,?,?,?,?)''',
        [scope.bookId, scope.identity, chunk.start, chunk.end, chunk.id, raw],
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}
