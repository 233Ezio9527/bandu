import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/shelf_physics.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_layout.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/shelf_view_preferences.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  late ShelfRepository shelf;
  late ShelfLayoutRepository repository;
  var sequence = 0;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-shelf-layout-');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    shelf = ShelfRepository(store, root);
    repository = ShelfLayoutRepository(shelf);
  });
  tearDown(() async {
    await store.close();
    if (!root.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-shelf-layout-')) {
      throw StateError('Unexpected test directory');
    }
    await root.delete(recursive: true);
  });

  Future<BookEntry> seed(String title, {String? body}) async {
    final text = body ?? '$title正文';
    final file = File('${root.path}/originals/${sequence++}.txt');
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
    final id = await store.addBook(title, file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    final bytes = utf8.encode(text);
    await store.saveOriginalFingerprint(
      id,
      '原书.txt',
      'txt',
      SourceFingerprint('${sha256.convert(bytes)}', bytes.length),
    );
    return (await shelf.byId(id))!.book;
  }

  ShelfLayout sample() => ShelfLayout(
    levels: const [
      ShelfLevel(id: 'main', name: '正在读'),
      ShelfLevel(id: 'fiction', name: '小说与故事'),
    ],
    series: const [
      ShelfSeries(
        id: 'trilogy',
        shelfId: 'fiction',
        name: '三部曲',
        position: 1.5,
      ),
    ],
    books: {
      for (final pose in BookPose.values)
        'book-${pose.name}': BookPlacement(
          shelfId: 'fiction',
          seriesId: 'trilogy',
          position: pose.index + .25,
          pose: pose,
        ),
    },
  );

  ShelfLayout moveFixture() => const ShelfLayout(
    levels: [
      ShelfLevel(id: 'main', name: '第一层'),
      ShelfLevel(id: 'second', name: '第二层'),
    ],
    series: [
      ShelfSeries(id: 'alpha', shelfId: 'main', name: '系列甲'),
      ShelfSeries(id: 'beta', shelfId: 'second', name: '系列乙'),
    ],
    books: {
      'a': BookPlacement(seriesId: 'alpha', position: 10, pose: BookPose.flat),
      'b': BookPlacement(seriesId: 'alpha', position: 19.75),
      'c': BookPlacement(seriesId: 'alpha', position: 30),
      'd': BookPlacement(shelfId: 'second', seriesId: 'beta', position: 8),
      'e': BookPlacement(shelfId: 'second', position: 25),
      'unseen': BookPlacement(position: 87, pose: BookPose.leanLeft),
    },
  );

  List<String> ordered(ShelfLayout layout, String shelfId, [String? seriesId]) {
    final entries =
        layout.books.entries
            .where(
              (e) => e.value.shelfId == shelfId && e.value.seriesId == seriesId,
            )
            .toList()
          ..sort((a, b) => a.value.position.compareTo(b.value.position));
    return entries.map((e) => e.key).toList();
  }

  test(
    'legacy layouts remain readable and free coordinates round-trip',
    () async {
      final legacy = ShelfLayout.fromJson(moveFixture().toJson());
      expect(legacy.books['a']!.x, isNull);
      expect(legacy.series.first.y, isNull);
      final layout = legacy.copyWith(
        books: {
          ...legacy.books,
          'a': legacy.books['a']!.copyWith(x: .1729, y: .0471),
        },
        series: [
          legacy.series.first.copyWith(x: .8347, y: .027),
          legacy.series.last,
        ],
      );
      await repository.save(layout);
      final reopened = await ShelfLayoutRepository(ShelfRepository(store, root))
          .load();
      expect(reopened.toJson(), layout.toJson());
      expect(reopened.books['a']!.x, .1729);
      expect(reopened.books['a']!.y, .0471);
      expect(reopened.series.first.x, .8347);
      expect(reopened.series.first.y, .027);
      expect(reopened.books['a']!.copyWith(clearCoordinates: true).x, isNull);
    },
  );

  test('free drops preserve exact coordinates, pose, and sibling ranks', () {
    final before = moveFixture();
    final after = moveShelfBook(
      before,
      identity: 'a',
      shelfId: 'second',
      seriesId: 'beta',
      x: .38179,
      y: .06241,
    );
    expect(after.books['a']!.x, .38179);
    expect(after.books['a']!.y, .06241);
    expect(after.books['a']!.position, greaterThan(after.books['d']!.position));
    expect(after.books['a']!.pose, BookPose.flat);
    expect(after.books['a']!.seriesId, 'beta');
    for (final key in before.books.keys.where((key) => key != 'a')) {
      expect(after.books[key]!.toJson(), before.books[key]!.toJson());
    }
    final out = moveShelfBook(
      after,
      identity: 'a',
      shelfId: 'main',
      x: .743,
      y: .133,
    );
    expect(out.books['a']!.seriesId, isNull);
    expect(out.books['a']!.pose, BookPose.flat);
    expect(
      out.books['a']!.position,
      greaterThan(out.books['unseen']!.position),
    );
    expect(out.books['a']!.x, .743);
    expect(out.books['a']!.y, .133);
  });

  test('first free gesture freezes old gaps without overwriting metadata or coordinates', () {
    final original = moveFixture();
    final spine = '${List.filled(64, 'b').join()}.png';
    final before = original.copyWith(
      books: {
        ...original.books,
        'a': original.books['a']!.copyWith(spineCover: spine),
        'c': original.books['c']!.copyWith(x: .77, y: .04),
      },
    );
    final after = moveShelfBook(
      before,
      identity: 'a',
      shelfId: 'second',
      x: .6,
      y: .1,
      initialPlacements: const {
        'a': BookPlacement(seriesId: 'alpha', x: .1, y: .01),
        'b': BookPlacement(
          seriesId: 'alpha',
          position: -9,
          pose: BookPose.flat,
          x: .4,
          y: .02,
        ),
        'c': BookPlacement(seriesId: 'alpha', x: .99, y: .88),
        'new': BookPlacement(position: 123, x: .123, y: .045),
      },
      initialSeries: const {
        'alpha': ShelfSeries(
          id: 'alpha',
          shelfId: 'main',
          name: '错误的新名称',
          position: -1,
          x: .28,
          y: .015,
        ),
      },
    );
    expect(after.books['a']!.spineCover, spine);
    expect(after.books['a']!.pose, BookPose.flat);
    expect(after.books['b']!.x, .4);
    expect(after.books['b']!.y, .02);
    expect(after.books['b']!.position, 19.75);
    expect(after.books['b']!.pose, BookPose.upright);
    expect(after.books['c']!.x, .77);
    expect(after.books['c']!.y, .04);
    expect(after.books['new']!.x, .123);
    expect(after.books['unseen']!.toJson(), before.books['unseen']!.toJson());
    expect(after.series.first.x, .28);
    expect(after.series.first.y, .015);
    expect(after.series.first.name, '系列甲');
    expect(after.series.first.position, 0);
    final again = moveShelfBook(
      after,
      identity: 'a',
      shelfId: 'main',
      x: .9,
      y: .07,
      initialPlacements: const {
        'b': BookPlacement(seriesId: 'alpha', x: .01, y: .99),
      },
    );
    expect(again.books['b']!.toJson(), after.books['b']!.toJson());
  });

  test('moving a series carries every member and preserves local placement and poses', () {
    final original = moveFixture();
    final before = original.copyWith(
      books: {
        ...original.books,
        'a': original.books['a']!.copyWith(x: .17, y: .08),
        'offpage-member': const BookPlacement(
          seriesId: 'alpha',
          position: 92,
          pose: BookPose.leanRight,
          x: .84,
          y: .22,
        ),
      },
    );
    final after = moveShelfSeries(
      before,
      seriesId: 'alpha',
      shelfId: 'second',
      x: .5123,
      y: .1024,
      initialPlacements: const {
        'b': BookPlacement(seriesId: 'alpha', x: .36, y: .04),
      },
      initialSeries: const {
        'beta': ShelfSeries(
          id: 'beta',
          shelfId: 'second',
          name: '系列乙',
          x: .81,
          y: .01,
        ),
      },
    );
    expect(after.series.first.shelfId, 'second');
    expect(after.series.first.x, .5123);
    expect(after.series.first.y, .1024);
    expect(after.series.last.x, .81);
    for (final key in ['a', 'c', 'offpage-member']) {
      expect(
        after.books[key]!.toJson(),
        before.books[key]!.copyWith(shelfId: 'second').toJson(),
      );
    }
    expect(after.books['b']!.seriesId, 'alpha');
    expect(after.books['b']!.shelfId, 'second');
    expect(after.books['b']!.x, .36);
    expect(after.books['b']!.y, .04);
    expect(after.books['b']!.position, 19.75);
    expect(after.books['d']!.toJson(), before.books['d']!.toJson());
    expect(after.books['unseen']!.toJson(), before.books['unseen']!.toJson());
    expect(ShelfLayout.fromJson(after.toJson()).toJson(), after.toJson());
  });

  test('settled unequal stacks survive saving and reopening without changing order', () async {
    const heights = {'base': 100.0, 'middle': 40.0, 'top': 30.0};
    final before = ShelfLayout.initial().copyWith(
      books: const {
        'base': BookPlacement(position: 0, x: 0, y: 200 / 8192),
        'middle': BookPlacement(position: 1, x: 0, y: 160 / 8192),
        'top': BookPlacement(position: 2, x: 0, y: 130 / 8192),
      },
    );
    List<ShelfPhysicsItem> bodies(ShelfLayout layout) => [
      for (final entry in layout.books.entries)
        ShelfPhysicsItem(
          id: entry.key,
          x: 0,
          y: entry.value.y! * 8192,
          width: 100,
          height: heights[entry.key]!,
          order: entry.value.position,
        ),
    ];
    final preview = tryDropShelf(
      width: 100,
      height: 300,
      items: bodies(before),
      candidate: const ShelfPhysicsItem(
        id: 'base',
        x: 0,
        y: 0,
        width: 100,
        height: 100,
      ),
    )!;
    expect(preview.placements['middle']!.bottom, 300);
    expect(preview.placements['top']!.bottom, 260);
    expect(preview.placements['base']!.bottom, 230);
    final moved = moveShelfBook(
      before,
      identity: 'base',
      shelfId: 'main',
      x: 0,
      y: preview.placements['base']!.top / 8192,
    );
    final settled = applySettledShelfCoordinates(
      moved,
      books: {
        for (final entry in preview.placements.entries)
          if (entry.key != 'base')
            entry.key: before.books[entry.key]!.copyWith(
              x: 0,
              y: entry.value.top / 8192,
            ),
      },
    );
    await repository.save(settled);
    final reopened = await ShelfLayoutRepository(shelf).load();
    final rendered = settleShelf(
      width: 100,
      height: 300,
      items: bodies(reopened),
    );
    expect(rendered.fitsAll, isTrue);
    for (final entry in preview.placements.entries) {
      expect(rendered.placements[entry.key]!.top, entry.value.top);
      expect(rendered.placements[entry.key]!.left, entry.value.left);
    }
  });

  test(
    'authoritative settled coordinates preserve all non-coordinate metadata',
    () {
      final original = moveFixture();
      final before = original.copyWith(
        books: {
          ...original.books,
          'a': original.books['a']!.copyWith(
            x: .1,
            y: .2,
            spineCover: '${'a' * 64}.png',
          ),
        },
      );
      final after = applySettledShelfCoordinates(
        before,
        books: {
          'a': before.books['a']!.copyWith(
            x: .73,
            y: .031,
            pose: BookPose.leanRight,
            position: 999,
            spineCover: '${'b' * 64}.png',
          ),
        },
        series: {
          'alpha': before.series.first.copyWith(
            x: .4,
            y: .004,
            name: '不能替换的名称',
            position: 200,
          ),
        },
      );
      expect(
        after.books['a']!.toJson(),
        before.books['a']!.copyWith(x: .73, y: .031).toJson(),
      );
      expect(
        after.series.first.toJson(),
        before.series.first.copyWith(x: .4, y: .004).toJson(),
      );
      expect(after.books['unseen']!.toJson(), before.books['unseen']!.toJson());
      expect(after.books['b']!.toJson(), before.books['b']!.toJson());
      expect(after.series.last.toJson(), before.series.last.toJson());
    },
  );

  test('stale or invalid settled coordinates reject the whole update', () {
    final before = moveFixture();
    final snapshot = jsonEncode(before.toJson());
    final valid = before.books['b']!.copyWith(x: .6, y: .03);
    for (final bad in [
      const BookPlacement(shelfId: 'second', seriesId: 'alpha', x: .2, y: .03),
      const BookPlacement(seriesId: 'beta', x: .2, y: .03),
      const BookPlacement(seriesId: 'alpha'),
      const BookPlacement(seriesId: 'alpha', x: .2),
      const BookPlacement(seriesId: 'alpha', x: double.nan, y: .03),
      const BookPlacement(seriesId: 'alpha', x: .2, y: double.infinity),
      const BookPlacement(seriesId: 'alpha', x: 1.01, y: .03),
      const BookPlacement(seriesId: 'alpha', x: .2, y: -.03),
    ]) {
      expect(
        () =>
            applySettledShelfCoordinates(before, books: {'b': valid, 'a': bad}),
        throwsFormatException,
      );
      expect(jsonEncode(before.toJson()), snapshot);
    }
    expect(
      () => applySettledShelfCoordinates(before, books: {'unknown': valid}),
      throwsFormatException,
    );
    for (final bad in [
      const ShelfSeries(
        id: 'wrong',
        shelfId: 'main',
        name: '系列',
        x: .1,
        y: .02,
      ),
      const ShelfSeries(
        id: 'alpha',
        shelfId: 'second',
        name: '系列',
        x: .1,
        y: .02,
      ),
      const ShelfSeries(id: 'alpha', shelfId: 'main', name: '系列', x: .1),
      const ShelfSeries(
        id: 'alpha',
        shelfId: 'main',
        name: '系列',
        x: -.1,
        y: .02,
      ),
    ]) {
      expect(
        () => applySettledShelfCoordinates(
          before,
          books: {'b': valid},
          series: {'alpha': bad},
        ),
        throwsFormatException,
      );
      expect(jsonEncode(before.toJson()), snapshot);
    }
    expect(
      () => applySettledShelfCoordinates(
        before,
        series: {'unknown': before.series.first},
      ),
      throwsFormatException,
    );
  });

  test('pose-only changes retain free position and series membership', () {
    final original = moveFixture();
    final before = original.copyWith(
      books: {
        ...original.books,
        'a': original.books['a']!.copyWith(x: .334, y: .041),
      },
    );
    final after = moveShelfBook(
      before,
      identity: 'a',
      shelfId: 'main',
      seriesId: 'alpha',
      beforeIdentity: 'a',
      pose: BookPose.leanLeft,
    );
    expect(after.books['a']!.x, .334);
    expect(after.books['a']!.y, .041);
    expect(after.books['a']!.seriesId, 'alpha');
    expect(after.books['a']!.pose, BookPose.leanLeft);
  });

  test(
    'overlapping free drops raise books and series without shifting siblings',
    () {
      final before = ShelfLayout.initial().copyWith(
        series: const [
          ShelfSeries(
            id: 'group',
            shelfId: 'main',
            name: '系列',
            position: 50,
            x: .2,
            y: .01,
          ),
        ],
        books: const {
          'a': BookPlacement(position: 10, x: .1, y: .01),
          'b': BookPlacement(position: 25, x: .2, y: .01),
          'child': BookPlacement(
            seriesId: 'group',
            position: 100,
            pose: BookPose.flat,
            x: .3,
            y: .05,
          ),
        },
      );
      final bookOnTop = moveShelfBook(
        before,
        identity: 'a',
        shelfId: 'main',
        x: .2,
        y: .01,
      );
      expect(bookOnTop.books['a']!.position, 51);
      expect(bookOnTop.books['b']!.toJson(), before.books['b']!.toJson());
      expect(bookOnTop.series.single.toJson(), before.series.single.toJson());
      final seriesOnTop = moveShelfSeries(
        bookOnTop,
        seriesId: 'group',
        shelfId: 'main',
        x: .2,
        y: .01,
      );
      expect(seriesOnTop.series.single.position, 52);
      expect(
        seriesOnTop.books['child']!.toJson(),
        before.books['child']!.toJson(),
      );
      expect(seriesOnTop.books['a']!.toJson(), bookOnTop.books['a']!.toJson());
      expect(
        ShelfLayout.fromJson(seriesOnTop.toJson()).series.single.position,
        52,
      );
    },
  );

  test(
    'paint rank overflow compacts ranks while retaining free coordinates',
    () {
      final before = ShelfLayout.initial().copyWith(
        series: const [
          ShelfSeries(
            id: 'group',
            shelfId: 'main',
            name: '系列',
            position: 1000000000,
            x: .6,
            y: .04,
          ),
        ],
        books: const {
          'a': BookPlacement(position: 10, x: .1, y: .01),
          'b': BookPlacement(position: 25, x: .2, y: .02),
        },
      );
      final after = moveShelfBook(
        before,
        identity: 'a',
        shelfId: 'main',
        x: .7,
        y: .08,
      );
      expect(
        after.books['a']!.position,
        greaterThan(after.series.single.position),
      );
      expect(after.books['b']!.x, .2);
      expect(after.books['b']!.y, .02);
      expect(after.series.single.x, .6);
      expect(after.series.single.y, .04);
      expect(ShelfLayout.fromJson(after.toJson()).toJson(), after.toJson());
    },
  );

  test(
    'invalid free coordinates and series destinations fail without publishing',
    () async {
      await repository.save(moveFixture());
      final previous = await repository.file.readAsBytes();
      for (final point in <(double?, double?)>[
        (.5, null),
        (null, .5),
        (-.1, .5),
        (.5, 1.01),
        (double.nan, .2),
        (.2, double.infinity),
      ]) {
        final bad = moveFixture().copyWith(
          books: {'a': BookPlacement(x: point.$1, y: point.$2)},
        );
        await expectLater(repository.save(bad), throwsFormatException);
        expect(await repository.file.readAsBytes(), previous);
        expect(
          () => moveShelfBook(
            moveFixture(),
            identity: 'a',
            shelfId: 'main',
            x: point.$1,
            y: point.$2,
          ),
          throwsFormatException,
        );
      }
      expect(
        () => moveShelfSeries(
          moveFixture(),
          seriesId: 'missing',
          shelfId: 'main',
          x: .1,
          y: .2,
        ),
        throwsFormatException,
      );
      expect(
        () => moveShelfSeries(
          moveFixture(),
          seriesId: 'alpha',
          shelfId: 'missing',
          x: .1,
          y: .2,
        ),
        throwsFormatException,
      );
      expect(
        () => moveShelfSeries(
          moveFixture(),
          seriesId: 'alpha',
          shelfId: 'main',
          x: double.nan,
          y: .2,
        ),
        throwsFormatException,
      );
      expect(
        () => ShelfLayout.fromJson(
          moveFixture()
              .copyWith(
                series: const [
                  ShelfSeries(id: 'alpha', shelfId: 'main', name: '甲', x: .3),
                  ShelfSeries(id: 'beta', shelfId: 'second', name: '乙'),
                ],
              )
              .toJson(),
        ),
        throwsFormatException,
      );
    },
  );

  test('manual reorder within a series removes source once and inserts before target', () {
    final before = moveFixture();
    final snapshot = jsonEncode(before.toJson());
    final after = moveShelfBook(
      before,
      identity: 'c',
      shelfId: 'main',
      seriesId: 'alpha',
      beforeIdentity: 'b',
    );
    expect(ordered(after, 'main', 'alpha'), ['a', 'c', 'b']);
    expect(after.books['a']!.position, 0);
    expect(after.books['c']!.position, 1024);
    expect(after.books['b']!.position, 2048);
    expect(after.books.length, before.books.length);
    expect(after.books['unseen']!.toJson(), before.books['unseen']!.toJson());
    expect(jsonEncode(before.toJson()), snapshot);
  });

  test('cross-shelf series move appends without altering unrelated or old-group entries', () {
    final before = moveFixture();
    final after = moveShelfBook(
      before,
      identity: 'a',
      shelfId: 'second',
      seriesId: 'beta',
    );
    expect(ordered(after, 'main', 'alpha'), ['b', 'c']);
    expect(ordered(after, 'second', 'beta'), ['d', 'a']);
    expect(after.books['a']!.pose, BookPose.flat);
    expect(after.books['a']!.shelfId, 'second');
    expect(after.books['a']!.seriesId, 'beta');
    expect(after.books['b']!.position, 19.75);
    expect(after.books['e']!.position, 25);
  });

  test('dragging out of a series clears membership and can change pose', () {
    final before = moveFixture();
    final after = moveShelfBook(
      before,
      identity: 'a',
      shelfId: 'second',
      beforeIdentity: 'e',
      pose: BookPose.leanRight,
    );
    expect(after.books['a']!.seriesId, isNull);
    expect(after.books['a']!.pose, BookPose.leanRight);
    expect(ordered(after, 'second'), ['a', 'e']);
    expect(ordered(after, 'second', 'beta'), ['d']);
  });

  test(
    'pose-only change preserves exact position, series, and spine artwork',
    () {
      final original = moveFixture();
      final spine = '${List.filled(64, 'a').join()}.png';
      final before = original.copyWith(
        books: {
          ...original.books,
          'b': original.books['b']!.copyWith(spineCover: spine),
        },
      );
      final after = moveShelfBook(
        before,
        identity: 'b',
        shelfId: 'main',
        seriesId: 'alpha',
        beforeIdentity: 'b',
        pose: BookPose.flat,
      );
      expect(after.books['b']!.position, 19.75);
      expect(after.books['b']!.seriesId, 'alpha');
      expect(after.books['b']!.spineCover, spine);
      expect(after.books['b']!.pose, BookPose.flat);
      expect(after.books['a']!.position, 10);
      expect(after.books['c']!.position, 30);
    },
  );

  test('invalid destinations reject the entire move rather than silently appending', () {
    final before = moveFixture();
    final snapshot = jsonEncode(before.toJson());
    final cases = <void Function()>[
      () => moveShelfBook(before, identity: 'a', shelfId: 'gone'),
      () => moveShelfBook(
        before,
        identity: 'a',
        shelfId: 'main',
        seriesId: 'beta',
      ),
      () => moveShelfBook(before, identity: 'gone', shelfId: 'main'),
      () => moveShelfBook(
        before,
        identity: 'a',
        shelfId: 'main',
        beforeIdentity: 'gone',
      ),
      () => moveShelfBook(
        before,
        identity: 'a',
        shelfId: 'main',
        seriesId: 'alpha',
        beforeIdentity: 'd',
      ),
      () => moveShelfBook(
        before,
        identity: 'a',
        shelfId: 'second',
        beforeIdentity: 'a',
      ),
    ];
    for (final operation in cases) {
      expect(operation, throwsFormatException);
      expect(jsonEncode(before.toJson()), snapshot);
    }
  });

  test('visible defaults seed missing placements while preserving saved and unseen entries', () {
    final before = moveFixture();
    final after = moveShelfBook(
      before,
      identity: 'new',
      shelfId: 'main',
      beforeIdentity: 'unseen',
      initialPlacements: const {
        'new': BookPlacement(position: -50),
        'b': BookPlacement(position: -500),
      },
    );
    expect(ordered(after, 'main'), ['new', 'unseen']);
    expect(after.books['b']!.seriesId, 'alpha');
    expect(after.books['b']!.position, 19.75);
    expect(after.books['unseen']!.pose, BookPose.leanLeft);
    expect(after.books.length, before.books.length + 1);
    expect(after.books['d']!.toJson(), before.books['d']!.toJson());
  });

  test(
    'named levels, series, order, and every pose survive a fresh repository',
    () async {
      expect((await repository.load()).levels.single.name, '书架 1');
      final layout = sample();
      await repository.save(layout);
      final reopened = ShelfLayoutRepository(ShelfRepository(store, root));
      final result = await reopened.load();
      expect(result.toJson(), layout.toJson());
      expect(result.books.values.map((v) => v.pose), BookPose.values);
      expect(
        result.books['book-flat']!.copyWith(clearSeries: true).seriesId,
        isNull,
      );
      expect(
        (await store.customSelect('PRAGMA user_version').getSingle())
            .data
            .values
            .single,
        32,
      );
    },
  );

  test('queued writes capture the accepted state and are visible across repository instances', () async {
    final values = <String, BookPlacement>{
      'first': const BookPlacement(position: 1),
    };
    final first = repository.save(
      ShelfLayout.initial().copyWith(books: values),
    );
    values['first'] = const BookPlacement(position: 999);
    final secondInstance = ShelfLayoutRepository(shelf);
    final queuedRead = secondInstance.load();
    await first;
    expect((await queuedRead).books['first']!.position, 1);
    final next = secondInstance.save(sample());
    expect((await repository.load()).series.single.name, '三部曲');
    await next;
  });

  test('cancellation immediately before publication preserves prior bytes and releases queue', () async {
    await repository.save(sample());
    final prior = await repository.file.readAsBytes();
    var checks = 0;
    await expectLater(
      repository.save(ShelfLayout.initial(), canCommit: () => ++checks < 2),
      throwsFormatException,
    );
    expect(checks, 2);
    expect(await repository.file.readAsBytes(), prior);
    expect(root.listSync().where((f) => f.path.endsWith('.pending')), isEmpty);
    await repository.save(ShelfLayout.initial());
    expect((await repository.load()).books, isEmpty);
  });

  test(
    'bad relationships and unsafe artwork never replace a valid saved layout',
    () async {
      await repository.save(sample());
      final prior = await repository.file.readAsBytes();
      final bad = <ShelfLayout>[
        const ShelfLayout(levels: []),
        ShelfLayout.initial().copyWith(
          levels: const [
            ShelfLevel(id: 'same', name: '一'),
            ShelfLevel(id: 'same', name: '二'),
          ],
        ),
        ShelfLayout.initial().copyWith(
          series: const [
            ShelfSeries(id: 'series', shelfId: 'missing', name: '系列'),
          ],
        ),
        ShelfLayout.initial().copyWith(
          books: const {'a': BookPlacement(shelfId: 'missing')},
        ),
        ShelfLayout.initial().copyWith(
          books: const {'a': BookPlacement(seriesId: 'missing')},
        ),
        sample().copyWith(
          books: const {
            'a': BookPlacement(shelfId: 'main', seriesId: 'trilogy'),
          },
        ),
        ShelfLayout.initial().copyWith(
          books: const {'a': BookPlacement(position: double.nan)},
        ),
        ShelfLayout.initial().copyWith(
          books: const {'a': BookPlacement(spineCover: '../reader.sqlite')},
        ),
        ShelfLayout.initial().copyWith(
          levels: const [ShelfLevel(id: 'main', name: '错误\n名称')],
        ),
      ];
      for (final layout in bad) {
        await expectLater(repository.save(layout), throwsFormatException);
        expect(await repository.file.readAsBytes(), prior);
      }
      final invalidPose = sample().toJson();
      (invalidPose['books'] as Map)['book-flat']['pose'] = 'upsideDown';
      expect(() => ShelfLayout.fromJson(invalidPose), throwsFormatException);
    },
  );

  test(
    'corrupt and newer layout files are reported without being overwritten',
    () async {
      await root.create(recursive: true);
      for (final text in [
        '{',
        '{"version":2,"levels":[],"series":[],"books":{}}',
      ]) {
        await repository.file.writeAsString(text);
        await expectLater(repository.load(), throwsFormatException);
        expect(await repository.file.readAsString(), text);
      }
    },
  );

  test('physical layout stays scoped to actual restored library instead of device container', () async {
    final a = Directory('${root.path}/restored-libraries/restore-one');
    final b = Directory('${root.path}/restored-libraries/restore-two');
    final first = ShelfLayoutRepository(ShelfRepository(store, a));
    final second = ShelfLayoutRepository(ShelfRepository(store, b));
    await first.save(sample());
    expect((await second.load()).books, isEmpty);
    expect((await first.load()).series.single.id, 'trilogy');
    expect(await File('${root.path}/shelf-layout.json').exists(), isFalse);
  });

  test(
    'logical identity persists through metadata changes and source replacement',
    () async {
      final original = await seed('原书', body: '第一版正文');
      final oldKey = (await repository.identities([original]))[original.id]!;
      await repository.save(
        ShelfLayout.initial().copyWith(
          books: {
            oldKey: const BookPlacement(pose: BookPose.leanRight, position: 3),
          },
        ),
      );
      await shelf.edit(
        original.id,
        title: '更改书名',
        group: '',
        tags: ['标签'],
        author: '新作者',
      );
      expect(
        (await repository.identities([
          (await shelf.byId(original.id))!.book,
        ]))[original.id],
        oldKey,
      );
      final incoming = await seed('更新', body: '第二版正文与新增内容');
      final versions = SourceVersions(
        store,
        Directory('${root.path}/originals'),
      );
      await versions.publish(await versions.prepare(original.id), incoming.id);
      final keys = await repository.identities([original, incoming]);
      expect(keys[original.id], oldKey);
      expect(keys[incoming.id], oldKey);
      expect(
        (await repository.load()).books[keys[incoming.id]]!.pose,
        BookPose.leanRight,
      );
    },
  );

  test(
    'a recycled SQLite book id cannot inherit a removed book placement',
    () async {
      final original = await seed('删除前');
      final oldKey = (await repository.identities([original]))[original.id]!;
      await shelf.trash(original.id, true);
      await shelf.purge(original.id);
      final replacement = await seed('新导入');
      expect(replacement.id, original.id);
      expect(
        (await repository.identities([replacement]))[replacement.id],
        isNot(oldKey),
      );
      await expectLater(
        repository.identities([
          const BookEntry(999999, 'missing', '/missing', 0, 0, 'ready', 'text'),
        ]),
        throwsFormatException,
      );
    },
  );

  test(
    'spine uploads are bounded and shared files remain while referenced',
    () async {
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aEucAAAAASUVORK5CYII=',
      );
      final name = await repository.saveSpine(png);
      expect(await repository.spineFile(name).readAsBytes(), png);
      expect(await repository.saveSpine(png), name);
      expect(
        () => repository.spineFile('../outside.png'),
        throwsFormatException,
      );
      await repository.save(
        ShelfLayout.initial().copyWith(
          books: {
            'first': BookPlacement(spineCover: name),
            'second': BookPlacement(spineCover: name),
          },
        ),
      );
      await repository.deleteSpine(name);
      expect(await repository.spineFile(name).exists(), isTrue);
      await repository.save(ShelfLayout.initial());
      await repository.deleteSpine(name);
      expect(await repository.spineFile(name).exists(), isFalse);
      var checks = 0;
      await expectLater(
        repository.saveSpine(png, canCommit: () => ++checks < 2),
        throwsFormatException,
      );
      expect(await repository.spineFile(name).exists(), isFalse);
      await expectLater(
        repository.saveSpine(Uint8List(40)),
        throwsFormatException,
      );
      final huge = Uint8List.fromList(png);
      ByteData.sublistView(huge).setUint32(16, 40000001);
      await expectLater(repository.saveSpine(huge), throwsFormatException);
    },
  );

  test(
    'view preference remembers physical versus covers and reads legacy choices',
    () async {
      final preference = ShelfViewPreferences(root);
      expect((await preference.load()).realistic, isTrue);
      await File('${root.path}/device-shelf-view.json').writeAsString(
        jsonEncode({
          'version': 1,
          'list': false,
          'order': 'title',
          'contentType': null,
        }),
      );
      expect((await preference.load()).realistic, isTrue);
      expect((await preference.load()).order, ShelfOrder.title);
      await preference.save(const ShelfViewSettings(realistic: false));
      expect((await ShelfViewPreferences(root).load()).realistic, isFalse);
      await preference.save(const ShelfViewSettings(realistic: true));
      expect((await ShelfViewPreferences(root).load()).realistic, isTrue);
    },
  );
}
