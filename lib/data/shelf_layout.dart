import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import 'reader_store.dart';
import 'restore_paths.dart';
import 'shelf_repository.dart';

enum BookPose { upright, flat, leanLeft, leanRight }

class ShelfLevel {
  const ShelfLevel({required this.id, required this.name});
  final String id, name;

  ShelfLevel copyWith({String? id, String? name}) =>
      ShelfLevel(id: id ?? this.id, name: name ?? this.name);

  Map<String, Object?> toJson() => {'id': id, 'name': name};
}

class ShelfSeries {
  const ShelfSeries({
    required this.id,
    required this.shelfId,
    required this.name,
    this.position = 0,
    this.x,
    this.y,
  });
  final String id, shelfId, name;
  final double position;

  /// Normalized left/top within the available travel of the shelf canvas.
  /// Both values are absent for layouts saved before free placement existed.
  final double? x, y;

  ShelfSeries copyWith({
    String? id,
    String? shelfId,
    String? name,
    double? position,
    double? x,
    double? y,
    bool clearCoordinates = false,
  }) => ShelfSeries(
    id: id ?? this.id,
    shelfId: shelfId ?? this.shelfId,
    name: name ?? this.name,
    position: position ?? this.position,
    x: clearCoordinates ? null : x ?? this.x,
    y: clearCoordinates ? null : y ?? this.y,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'shelfId': shelfId,
    'name': name,
    'position': position,
    if (x != null) 'x': x,
    if (y != null) 'y': y,
  };
}

class BookPlacement {
  const BookPlacement({
    this.shelfId = 'main',
    this.seriesId,
    this.position = 0,
    this.pose = BookPose.upright,
    this.spineCover = '',
    this.x,
    this.y,
  });
  final String shelfId, spineCover;
  final String? seriesId;
  final double position;
  final BookPose pose;

  /// Coordinates are relative to the containing shelf or series interior.
  final double? x, y;

  BookPlacement copyWith({
    String? shelfId,
    String? seriesId,
    bool clearSeries = false,
    double? position,
    BookPose? pose,
    String? spineCover,
    double? x,
    double? y,
    bool clearCoordinates = false,
  }) => BookPlacement(
    shelfId: shelfId ?? this.shelfId,
    seriesId: clearSeries ? null : seriesId ?? this.seriesId,
    position: position ?? this.position,
    pose: pose ?? this.pose,
    spineCover: spineCover ?? this.spineCover,
    x: clearCoordinates ? null : x ?? this.x,
    y: clearCoordinates ? null : y ?? this.y,
  );

  Map<String, Object?> toJson() => {
    'shelfId': shelfId,
    'seriesId': seriesId,
    'position': position,
    'pose': pose.name,
    'spineCover': spineCover,
    if (x != null) 'x': x,
    if (y != null) 'y': y,
  };
}

/// Physical arrangement belongs to this library on this device. It is not part
/// of the portable database or the existing backup/restore format.
class ShelfLayout {
  const ShelfLayout({
    required this.levels,
    this.series = const [],
    this.books = const {},
  });
  final List<ShelfLevel> levels;
  final List<ShelfSeries> series;
  final Map<String, BookPlacement> books;

  factory ShelfLayout.initial() => const ShelfLayout(
    levels: [ShelfLevel(id: 'main', name: '书架 1')],
  );

  ShelfLayout copyWith({
    List<ShelfLevel>? levels,
    List<ShelfSeries>? series,
    Map<String, BookPlacement>? books,
  }) => ShelfLayout(
    levels: levels ?? this.levels,
    series: series ?? this.series,
    books: books ?? this.books,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'levels': levels.map((v) => v.toJson()).toList(),
    'series': series.map((v) => v.toJson()).toList(),
    'books': books.map((k, v) => MapEntry(k, v.toJson())),
  };

  factory ShelfLayout.fromJson(Object? source) {
    final value = _map(source);
    if (value['version'] != 1) {
      throw const FormatException('不支持的书架布局版本');
    }
    final rawLevels = value['levels'],
        rawSeries = value['series'],
        rawBooks = value['books'];
    if (rawLevels is! List ||
        rawLevels.isEmpty ||
        rawLevels.length > 500 ||
        rawSeries is! List ||
        rawSeries.length > 5000 ||
        rawBooks is! Map ||
        rawBooks.length > 20000) {
      throw const FormatException('书架布局数量或格式无效');
    }
    final levels = <ShelfLevel>[], series = <ShelfSeries>[];
    final shelfIds = <String>{}, seriesById = <String, ShelfSeries>{};
    for (final raw in rawLevels) {
      final row = _map(raw);
      final id = _id(row['id']), name = _name(row['name'], 60);
      if (!shelfIds.add(id)) throw const FormatException('书架层标识重复');
      levels.add(ShelfLevel(id: id, name: name));
    }
    for (final raw in rawSeries) {
      final row = _map(raw);
      _coordinates(row['x'], row['y']);
      final item = ShelfSeries(
        id: _id(row['id']),
        shelfId: _id(row['shelfId']),
        name: _name(row['name'], 80),
        position: _position(row['position']),
        x: (row['x'] as num?)?.toDouble(),
        y: (row['y'] as num?)?.toDouble(),
      );
      if (!shelfIds.contains(item.shelfId) || seriesById.containsKey(item.id)) {
        throw const FormatException('系列书标识重复或所属书架不存在');
      }
      series.add(item);
      seriesById[item.id] = item;
    }
    final books = <String, BookPlacement>{};
    for (final entry in rawBooks.entries) {
      final key = entry.key;
      if (key is! String || !RegExp(r'^[A-Za-z0-9:_-]{1,160}$').hasMatch(key)) {
        throw const FormatException('书籍摆放身份无效');
      }
      final row = _map(entry.value);
      _coordinates(row['x'], row['y']);
      final shelfId = _id(row['shelfId']);
      final seriesId = row['seriesId'] == null ? null : _id(row['seriesId']);
      final pose = row['pose'];
      final spineCover = row['spineCover'];
      if (!shelfIds.contains(shelfId) ||
          seriesId != null && seriesById[seriesId]?.shelfId != shelfId ||
          pose is! String ||
          !BookPose.values.any((p) => p.name == pose) ||
          spineCover is! String ||
          spineCover.isNotEmpty && !_spineName.hasMatch(spineCover)) {
        throw const FormatException('书籍所属书架、系列、摆放或书脊封面无效');
      }
      books[key] = BookPlacement(
        shelfId: shelfId,
        seriesId: seriesId,
        position: _position(row['position']),
        pose: BookPose.values.firstWhere((p) => p.name == pose),
        spineCover: spineCover,
        x: (row['x'] as num?)?.toDouble(),
        y: (row['y'] as num?)?.toDouble(),
      );
    }
    return ShelfLayout(
      levels: List.unmodifiable(levels),
      series: List.unmodifiable(series),
      books: Map.unmodifiable(books),
    );
  }

  static Map _map(Object? value) {
    if (value is! Map || value.keys.any((k) => k is! String)) {
      throw const FormatException('书架布局格式无效');
    }
    return value;
  }

  static String _id(Object? value) {
    if (value is! String || !RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(value)) {
      throw const FormatException('书架或系列标识无效');
    }
    return value;
  }

  static String _name(Object? value, int maximum) {
    if (value is! String ||
        value.trim().isEmpty ||
        value.length > maximum ||
        value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      throw FormatException('名称须为 1 至 $maximum 字符，不能包含控制字符');
    }
    return value.trim();
  }

  static double _position(Object? value) {
    if (value is! num || !value.isFinite || value.abs() > 1000000000) {
      throw const FormatException('书籍或系列的摆放位置无效');
    }
    return value.toDouble();
  }

  static void _coordinates(Object? x, Object? y) {
    if (x == null && y == null) return;
    if (x is! num ||
        y is! num ||
        !x.isFinite ||
        !y.isFinite ||
        x < 0 ||
        x > 1 ||
        y < 0 ||
        y > 1) {
      throw const FormatException('自由摆放坐标须成对提供，且在 0 至 1 之间');
    }
  }
}

final _spineName = RegExp(r'^[a-f0-9]{64}\.png$');

/// Freeze the rendered defaults once, without replacing saved book metadata or
/// positions. This leaves the old gap when a legacy book is first dragged away.
ShelfLayout _seedShelfCoordinates(
  ShelfLayout layout,
  Map<String, BookPlacement> initialPlacements,
  Map<String, ShelfSeries> initialSeries,
) {
  final books = {...initialPlacements, ...layout.books};
  for (final entry in layout.books.entries) {
    final seed = initialPlacements[entry.key];
    if (entry.value.x == null &&
        seed?.x != null &&
        seed!.shelfId == entry.value.shelfId &&
        seed.seriesId == entry.value.seriesId) {
      books[entry.key] = entry.value.copyWith(x: seed.x, y: seed.y);
    }
  }
  return ShelfLayout.fromJson(
    layout
        .copyWith(
          books: books,
          series: [
            for (final series in layout.series)
              if (series.x == null &&
                  initialSeries[series.id]?.x != null &&
                  initialSeries[series.id]!.shelfId == series.shelfId)
                series.copyWith(
                  x: initialSeries[series.id]!.x,
                  y: initialSeries[series.id]!.y,
                )
              else
                series,
          ],
        )
        .toJson(),
  );
}

/// Position is also the durable paint order after coordinates are present.
/// A rare rank overflow compacts sibling ranks without changing their x/y.
({ShelfLayout layout, double rank}) _frontRank(
  ShelfLayout layout,
  String shelfId,
  String? seriesId,
) {
  final siblings = <({String id, bool series, double rank})>[
    for (final entry in layout.books.entries)
      if (entry.value.shelfId == shelfId && entry.value.seriesId == seriesId)
        (id: entry.key, series: false, rank: entry.value.position),
    if (seriesId == null)
      for (final group in layout.series)
        if (group.shelfId == shelfId)
          (id: group.id, series: true, rank: group.position),
  ]..sort((a, b) => a.rank.compareTo(b.rank));
  final last = siblings.isEmpty ? -1.0 : siblings.last.rank;
  if (last < 999999999) return (layout: layout, rank: last + 1);
  final books = {...layout.books};
  final groups = {for (final group in layout.series) group.id: group};
  for (var i = 0; i < siblings.length; i++) {
    final sibling = siblings[i];
    if (sibling.series) {
      groups[sibling.id] = groups[sibling.id]!.copyWith(position: i.toDouble());
    } else {
      books[sibling.id] = books[sibling.id]!.copyWith(position: i.toDouble());
    }
  }
  return (
    layout: layout.copyWith(
      books: Map.unmodifiable(books),
      series: List.unmodifiable(groups.values),
    ),
    rank: siblings.length.toDouble(),
  );
}

/// Move one logical book without losing placements outside the visible page.
/// Defaults seed only books which have no saved placement yet. A drop before
/// itself is a pose change and preserves its exact location and relative rank.
ShelfLayout moveShelfBook(
  ShelfLayout layout, {
  required String identity,
  required String shelfId,
  String? seriesId,
  String? beforeIdentity,
  BookPose? pose,
  double? x,
  double? y,
  Map<String, BookPlacement> initialPlacements = const {},
  Map<String, ShelfSeries> initialSeries = const {},
}) {
  ShelfLayout._coordinates(x, y);
  final snapshot = _seedShelfCoordinates(
    layout,
    initialPlacements,
    initialSeries,
  );
  if (!snapshot.levels.any((level) => level.id == shelfId)) {
    throw const FormatException('目标书架已不存在，请刷新后重新拖动');
  }
  if (seriesId != null &&
      !snapshot.series.any((s) => s.id == seriesId && s.shelfId == shelfId)) {
    throw const FormatException('目标系列已不存在或不属于这层书架');
  }
  final entries = {...snapshot.books};
  final previous = entries[identity];
  if (previous == null) {
    throw const FormatException('要移动的书籍已不存在，请刷新后重新拖动');
  }
  if (x != null && y != null) {
    final front = _frontRank(snapshot, shelfId, seriesId);
    final raised = {...front.layout.books};
    raised[identity] = previous.copyWith(
      shelfId: shelfId,
      seriesId: seriesId,
      clearSeries: seriesId == null,
      x: x,
      y: y,
      pose: pose,
      position: front.rank,
    );
    return front.layout.copyWith(books: Map.unmodifiable(raised));
  }
  if (beforeIdentity == identity) {
    if (previous.shelfId != shelfId || previous.seriesId != seriesId) {
      throw const FormatException('原地切换摆放方式不能改变所属书架或系列');
    }
    entries[identity] = previous.copyWith(pose: pose ?? previous.pose);
    return snapshot.copyWith(books: Map.unmodifiable(entries));
  }
  if (beforeIdentity != null) {
    final target = entries[beforeIdentity];
    if (target == null ||
        target.shelfId != shelfId ||
        target.seriesId != seriesId) {
      throw const FormatException('目标书籍已变化，请刷新后重新拖动');
    }
  }
  entries.remove(identity);
  final destination =
      entries.entries
          .where(
            (entry) =>
                entry.value.shelfId == shelfId &&
                entry.value.seriesId == seriesId,
          )
          .toList()
        ..sort((a, b) {
          final rank = a.value.position.compareTo(b.value.position);
          return rank == 0 ? a.key.compareTo(b.key) : rank;
        });
  final index = beforeIdentity == null
      ? destination.length
      : destination.indexWhere((entry) => entry.key == beforeIdentity);
  destination.insert(
    index,
    MapEntry(
      identity,
      previous.copyWith(
        shelfId: shelfId,
        seriesId: seriesId,
        clearSeries: seriesId == null,
        pose: pose ?? previous.pose,
      ),
    ),
  );
  for (var i = 0; i < destination.length; i++) {
    final entry = destination[i];
    entries[entry.key] = entry.value.copyWith(position: i * 1024.0);
  }
  return snapshot.copyWith(books: Map.unmodifiable(entries));
}

/// Move a complete series. Child coordinates remain relative to its interior,
/// including members outside the currently visible page.
ShelfLayout moveShelfSeries(
  ShelfLayout layout, {
  required String seriesId,
  required String shelfId,
  required double x,
  required double y,
  Map<String, BookPlacement> initialPlacements = const {},
  Map<String, ShelfSeries> initialSeries = const {},
}) {
  ShelfLayout._coordinates(x, y);
  final snapshot = _seedShelfCoordinates(
    layout,
    initialPlacements,
    initialSeries,
  );
  if (!snapshot.levels.any((level) => level.id == shelfId) ||
      !snapshot.series.any((series) => series.id == seriesId)) {
    throw const FormatException('目标书架或要移动的系列已不存在');
  }
  final front = _frontRank(snapshot, shelfId, null);
  return front.layout.copyWith(
    series: List.unmodifiable([
      for (final series in front.layout.series)
        if (series.id == seriesId)
          series.copyWith(shelfId: shelfId, x: x, y: y, position: front.rank)
        else
          series,
    ]),
    books: Map.unmodifiable({
      for (final entry in front.layout.books.entries)
        entry.key: entry.value.seriesId == seriesId
            ? entry.value.copyWith(shelfId: shelfId)
            : entry.value,
    }),
  );
}

/// Persists the solver's complete supported positions after a book/series move.
///
/// Unlike default seeding, this deliberately replaces already-saved coordinates.
/// Only x/y are copied: pose, spine artwork, ordering, series membership, and
/// names remain those of [layout]. A stale container or missing identity rejects
/// the entire operation, so a snapshot cannot move unrelated books or series.
ShelfLayout applySettledShelfCoordinates(
  ShelfLayout layout, {
  Map<String, BookPlacement> books = const {},
  Map<String, ShelfSeries> series = const {},
}) {
  final currentSeries = {for (final entry in layout.series) entry.id: entry};
  void requireCoordinates(double? x, double? y) {
    if (x == null || y == null) {
      throw const FormatException('落稳后的书架坐标须成对提供');
    }
    ShelfLayout._coordinates(x, y);
  }

  for (final entry in books.entries) {
    final current = layout.books[entry.key], settled = entry.value;
    if (current == null ||
        current.shelfId != settled.shelfId ||
        current.seriesId != settled.seriesId) {
      throw const FormatException('书籍所属位置已变化，请重新拖动');
    }
    requireCoordinates(settled.x, settled.y);
  }
  for (final entry in series.entries) {
    final current = currentSeries[entry.key], settled = entry.value;
    if (current == null ||
        settled.id != entry.key ||
        current.shelfId != settled.shelfId) {
      throw const FormatException('系列所属书架已变化，请重新拖动');
    }
    requireCoordinates(settled.x, settled.y);
  }
  return layout.copyWith(
    books: Map.unmodifiable({
      for (final entry in layout.books.entries)
        entry.key: books.containsKey(entry.key)
            ? entry.value.copyWith(
                x: books[entry.key]!.x,
                y: books[entry.key]!.y,
              )
            : entry.value,
    }),
    series: List.unmodifiable([
      for (final entry in layout.series)
        if (series.containsKey(entry.id))
          entry.copyWith(x: series[entry.id]!.x, y: series[entry.id]!.y)
        else
          entry,
    ]),
  );
}

class ShelfLayoutRepository {
  ShelfLayoutRepository(this.repository);
  final ShelfRepository repository;
  Directory get root => repository.root;
  File get file => File(p.join(root.path, 'shelf-layout.json'));
  static const maxBytes = 8 * 1024 * 1024;
  static final _pending = <String, Future<void>>{};
  static var _sequence = 0;

  Future<T> _serial<T>(Future<T> Function() operation) {
    var key = p.normalize(p.absolute(file.path));
    if (Platform.isWindows) key = key.toLowerCase();
    final previous = _pending[key] ?? Future<void>.value();
    final result = previous.then<T>((_) => operation());
    final settled = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _pending[key] = settled;
    settled.then<void>((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return result;
  }

  static void _check(bool Function()? canCommit) {
    if (canCommit?.call() == false) {
      throw const FormatException('书库状态已变化，书架修改未保存');
    }
  }

  /// Invalid existing data is reported, never silently replaced with an empty
  /// bookcase. The caller can keep the last successfully loaded state visible.
  Future<ShelfLayout> load() => _serial(_read);

  Future<ShelfLayout> _read() async {
    verifyRestorePath(file.path);
    if (!await file.exists()) return ShelfLayout.initial();
    if (await file.length() > maxBytes) {
      throw const FormatException('书架布局文件过大');
    }
    return ShelfLayout.fromJson(jsonDecode(await file.readAsString()));
  }

  Future<void> save(ShelfLayout value, {bool Function()? canCommit}) async {
    // Capture and validate before joining the queue: later caller changes to
    // list/map instances must not alter a previously accepted drag operation.
    final snapshot = ShelfLayout.fromJson(value.toJson());
    final encoded = utf8.encode(jsonEncode(snapshot.toJson()));
    if (encoded.length > maxBytes) throw const FormatException('书架布局文件过大');
    await _serial(() async {
      _check(canCommit);
      verifyRestorePath(file.path);
      await root.create(recursive: true);
      final temporary = File(
        '${file.path}.${DateTime.now().microsecondsSinceEpoch}-${_sequence++}.pending',
      );
      try {
        verifyRestorePath(temporary.path);
        await temporary.writeAsBytes(encoded, flush: true);
        _check(canCommit);
        verifyRestorePath(file.path);
        await temporary.rename(file.path);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    });
  }

  /// Source versions share the original family member's identity. Including
  /// its creation time and original path prevents a recycled SQLite integer
  /// id from inheriting a permanently deleted book's placement.
  Future<Map<int, String>> identities(Iterable<BookEntry> entries) async {
    final ids = entries.map((b) => b.id).toSet().toList();
    if (ids.length > 20000 || ids.any((id) => id < 1)) {
      throw ArgumentError('书籍身份查询超出支持范围');
    }
    final result = <int, String>{};
    for (var start = 0; start < ids.length; start += 250) {
      final batch = ids.skip(start).take(250).toList();
      final rows = await repository.store.customSelect(
        '''SELECT current.book_id, origin.book_id origin_id,
          origin.created origin_created, b.path origin_path
        FROM book_versions current
        JOIN book_versions origin ON origin.family_id=current.family_id
          AND origin.revision=(SELECT MIN(v.revision) FROM book_versions v
            WHERE v.family_id=current.family_id)
        JOIN books b ON b.id=origin.book_id
        WHERE current.book_id IN (${List.filled(batch.length, '?').join(',')})''',
        variables: batch.map(Variable.new).toList(),
      ).get();
      for (final row in rows) {
        final material = jsonEncode([
          row.read<int>('origin_id'),
          row.read<String>('origin_created'),
          row.read<String>('origin_path'),
        ]);
        result[row.read<int>('book_id')] =
            'book-${sha256.convert(utf8.encode(material))}';
      }
    }
    if (result.length != ids.length) {
      throw const FormatException('书籍已变化或版本关系不完整，请刷新书架');
    }
    return result;
  }

  File spineFile(String name) {
    if (!_spineName.hasMatch(name)) throw const FormatException('书脊图片名称无效');
    final result = File(p.join(root.path, 'shelf-spines', name));
    verifyRestorePath(result.path);
    return result;
  }

  /// Accept only bounded PNG output from the UI's image decoder. Content-based
  /// names make a repeated upload harmless; publication is still guarded.
  Future<String> saveSpine(Uint8List png, {bool Function()? canCommit}) async {
    if (png.length < 33 || png.length > 12 * 1024 * 1024) {
      throw const FormatException('书脊图片为空或超过 12 MiB');
    }
    final bytes = Uint8List.fromList(png);
    const signature = [137, 80, 78, 71, 13, 10, 26, 10];
    if (List.generate(8, (i) => bytes[i] == signature[i]).contains(false) ||
        ascii.decode(bytes.sublist(12, 16), allowInvalid: true) != 'IHDR') {
      throw const FormatException('书脊图片必须是解码后的 PNG');
    }
    final header = ByteData.sublistView(bytes);
    final width = header.getUint32(16), height = header.getUint32(20);
    if (width == 0 || height == 0 || width * height > 40000000) {
      throw const FormatException('书脊图片尺寸无效或超过 4000 万像素');
    }
    final name = '${sha256.convert(bytes)}.png';
    await _serial(() async {
      _check(canCommit);
      final target = spineFile(name);
      if (await target.exists()) return;
      await target.parent.create(recursive: true);
      final temporary = File(
        '${target.path}.${DateTime.now().microsecondsSinceEpoch}-${_sequence++}.pending',
      );
      try {
        verifyRestorePath(temporary.path);
        await temporary.writeAsBytes(bytes, flush: true);
        _check(canCommit);
        verifyRestorePath(target.path);
        await temporary.rename(target.path);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    });
    return name;
  }

  /// Unreferenced artwork can be discarded after a cancelled metadata edit.
  /// Shared content-addressed files remain while any placement refers to them.
  Future<void> deleteSpine(String name) => _serial(() async {
    final target = spineFile(name);
    final layout = await _read();
    if (layout.books.values.any((b) => b.spineCover == name)) return;
    if (await target.exists()) await target.delete();
  });
}
