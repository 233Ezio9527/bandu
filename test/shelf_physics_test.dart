import 'dart:math' as math;
import 'dart:convert';

import 'package:bandu_reader/core/shelf_physics.dart';
import 'package:flutter_test/flutter_test.dart';

ShelfPhysicsItem item(
  String id, {
  double x = 0,
  double y = 0,
  double width = 80,
  double height = 60,
  double order = 0,
  bool floorOnly = false,
  double? contactX,
  bool canSupport = true,
  List<ShelfPhysicsPoint> shape = const [],
}) => ShelfPhysicsItem(
  id: id,
  x: x,
  y: y,
  width: width,
  height: height,
  order: order,
  floorOnly: floorOnly,
  contactX: contactX,
  canSupport: canSupport,
  shape: shape,
);

ShelfPhysicsItem lean(
  String id, {
  double x = 0,
  double angle = -.17,
  double order = 0,
}) {
  const width = 44.0, height = 176.0;
  final c = math.cos(angle), s = math.sin(angle).abs();
  final boxWidth = width * c + height * s;
  final boxHeight = height * c + width * s;
  return item(
    id,
    x: x,
    y: 300 - boxHeight,
    width: boxWidth,
    height: boxHeight,
    order: order,
    canSupport: false,
    contactX: angle < 0 ? height * s : width * c,
    shape: rotatedShelfFootprint(width: width, height: height, radians: angle),
  );
}

ShelfPhysicsResult settle(
  List<ShelfPhysicsItem> items, {
  double width = 400,
  double height = 300,
}) => settleShelf(width: width, height: height, items: items);

ShelfPhysicsResult? drop(
  List<ShelfPhysicsItem> items,
  ShelfPhysicsItem candidate, {
  double width = 400,
  double height = 300,
  double snapDistance = 0,
}) => tryDropShelf(
  width: width,
  height: height,
  items: items,
  candidate: candidate,
  snapDistance: snapDistance,
);

void expectSupported(
  ShelfPhysicsResult result, {
  double width = 400,
  double height = 300,
}) {
  final rectangles = result.placements.values.toList();
  for (var i = 0; i < rectangles.length; i++) {
    final a = rectangles[i];
    expect(a.left, greaterThanOrEqualTo(-1e-6));
    expect(a.top, greaterThanOrEqualTo(-1e-6));
    expect(a.right, lessThanOrEqualTo(width + 1e-6));
    expect(a.bottom, lessThanOrEqualTo(height + 1e-6));
    if ((a.bottom - height).abs() > 1e-6) {
      var contact = 0.0;
      var first = double.infinity, last = double.negativeInfinity;
      for (final b in rectangles) {
        if (identical(a, b) ||
            !b.canSupport ||
            (a.bottom - b.top).abs() > 1e-6) {
          continue;
        }
        final left = math.max(a.left, b.left);
        final right = math.min(a.right, b.right);
        if (right > left) {
          contact += right - left;
          first = math.min(first, left);
          last = math.max(last, right);
        }
      }
      expect(contact + 1e-6, greaterThanOrEqualTo(a.width * .5));
      expect(a.left + a.width / 2, greaterThan(first));
      expect(a.left + a.width / 2, lessThan(last));
    }
    for (var j = i + 1; j < rectangles.length; j++) {
      final b = rectangles[j];
      final horizontal = math.min(a.right, b.right) - math.max(a.left, b.left);
      final vertical = math.min(a.bottom, b.bottom) - math.max(a.top, b.top);
      if (a.shape.isEmpty && b.shape.isEmpty) {
        expect(horizontal > 1e-6 && vertical > 1e-6, isFalse);
      } else {
        expect(shelfFootprintsOverlap(a, b), isFalse);
      }
    }
  }
}

void main() {
  test('optional small edge magnetism snaps near walls and retains free positions elsewhere', () {
    expect(
      drop([], item('a', x: 2), snapDistance: 4)!.placements['a']!.left,
      0,
    );
    expect(
      drop([], item('a', x: -2), snapDistance: 4)!.placements['a']!.left,
      0,
    );
    expect(
      drop([], item('a', x: 318), snapDistance: 4)!.placements['a']!.right,
      400,
    );
    expect(
      drop([], item('a', x: 322), snapDistance: 4)!.placements['a']!.right,
      400,
    );
    expect(drop([], item('a', x: -4.1), snapDistance: 4), isNull);
    expect(
      drop([], item('a', x: 43.375), snapDistance: 4)!.placements['a']!.left,
      43.375,
    );
    expect(drop([], item('a', x: 2))!.placements['a']!.left, 2);
  });

  test('edge magnetism closes small neighbor gaps and corrects tiny pointer penetration', () {
    final neighbor = item('neighbor', x: 100, width: 80, height: 180);
    for (final x in [178.0, 183.0]) {
      final result = drop(
        [neighbor],
        item('new', x: x, width: 60, height: 180),
        snapDistance: 4,
      )!;
      expect(result.placements['new']!.left, 180);
      expect(result.placements['new']!.bottom, 300);
      expectSupported(result);
    }
    expect(
      drop([
        neighbor,
      ], item('new', x: 183, width: 60, height: 180))!.placements['new']!.left,
      183,
    );
  });

  test('edge magnetism uses actual lean silhouette contacts and stable stack edges', () {
    for (final angle in [-.17, .17]) {
      final base = lean('a', x: 90, angle: angle);
      final contact = 90 + 44 / math.cos(angle);
      for (final gap in [-2.0, 2.0]) {
        final result = drop(
          [base],
          lean('b', x: contact + gap, angle: angle),
          snapDistance: 4,
        )!;
        expect(result.placements['b']!.left, closeTo(contact, 1e-6));
        expect(result.placements['b']!.bottom, 300);
        expectSupported(result);
      }
    }
    final stacked = drop(
      [item('bottom', x: 100, width: 180, height: 40)],
      item('top', x: 102, width: 180, height: 40),
      snapDistance: 4,
    )!;
    expect(stacked.placements['top']!.left, 100);
    expect(stacked.placements['top']!.bottom, 260);
    expectSupported(stacked);
  });

  test(
    'edge magnetism cannot force an unsupported or full-shelf placement',
    () {
      expect(
        drop(
          [item('narrow', x: 90, width: 30, height: 180)],
          item('wide', x: .5, width: 200, height: 35),
          snapDistance: 4,
        ),
        isNull,
      );
      expect(
        drop(
          [item('full', width: 100, height: 300)],
          item('new', x: 2, width: 80, height: 40),
          width: 100,
          snapDistance: 4,
        ),
        isNull,
      );
      expect(
        () => drop([], item('a'), snapDistance: double.nan),
        throwsArgumentError,
      );
    },
  );

  test(
    'upright books touch both shelf walls and one another without padding',
    () {
      final result = drop(
        [item('left', width: 44, height: 180)],
        item('right', x: 44, width: 44, height: 180),
        width: 88,
      )!;
      expect(result.placements['left']!.left, 0);
      expect(
        result.placements['left']!.right,
        result.placements['right']!.left,
      );
      expect(result.placements['right']!.right, 88);
      expect(result.placements['right']!.bottom, 300);
      expectSupported(result, width: 88);
    },
  );

  test(
    'microscopic shelf-edge rounding is clamped but visible overhang rejects',
    () {
      final left = drop([], item('a', x: -.0000004))!;
      final right = drop([], item('a', x: 320.0000004))!;
      expect(left.placements['a']!.left, 0);
      expect(right.placements['a']!.right, 400);
      expect(drop([], item('a', x: -.0001)), isNull);
      expect(drop([], item('a', x: 320.0001)), isNull);
      final touching = drop(
        [item('left', width: 44, height: 180)],
        item('right', x: 44 - .0000004, width: 44, height: 180),
        width: 88,
      )!;
      expect(touching.placements['right']!.bottom, 300);
      expect(
        drop(
          [item('left', width: 44, height: 180)],
          item('right', x: 44 - .0001, width: 44, height: 180),
          width: 88,
        ),
        isNull,
      );
    },
  );

  test('both leaning silhouettes sit flush at either shelf wall', () {
    for (final angle in [-.17, .17]) {
      final body = lean('book', angle: angle);
      final left = drop([], body)!;
      final right = drop([], lean('book', x: 400 - body.width, angle: angle))!;
      expect(left.placements['book']!.left, 0);
      expect(right.placements['book']!.right, closeTo(400, 1e-9));
      expect(right.placements['book']!.bottom, 300);
      expectSupported(left);
      expectSupported(right);
    }
  });

  test(
    'parallel leaning books share their real edges despite overlapping AABBs',
    () {
      for (final angle in [-.17, .17]) {
        final spacing = 44 / math.cos(angle);
        final base = lean('a', x: 90, angle: angle);
        final result = drop([base], lean('b', x: 90 + spacing, angle: angle))!;
        expect(result.placements['b']!.left, 90 + spacing);
        expect(result.placements['b']!.bottom, 300);
        expect(
          result.placements['a']!.right,
          greaterThan(result.placements['b']!.left + 20),
        );
        expect(
          drop([base], lean('b', x: 90 + spacing - .01, angle: angle)),
          isNull,
        );
        expectSupported(result);
      }
    },
  );

  test('short books hug empty lower triangles of either leaning pose', () {
    final leftLean = lean('lean', x: 100);
    final leftContact = 100 + 176 * math.sin(.17) - 40 * math.tan(.17);
    final besideLeft = drop([
      leftLean,
    ], item('flat', x: leftContact - 80, width: 80, height: 40))!;
    expect(besideLeft.placements['flat']!.right, closeTo(leftContact, 1e-9));
    expect(besideLeft.placements['flat']!.right, greaterThan(leftLean.x + 20));
    expect(besideLeft.placements['flat']!.bottom, 300);
    expect(
      drop([
        leftLean,
      ], item('flat', x: leftContact - 80 + .01, width: 80, height: 40)),
      isNull,
    );

    final rightLean = lean('lean', x: 100, angle: .17);
    final rightContact = 100 + 44 * math.cos(.17) + 40 * math.tan(.17);
    final besideRight = drop([
      rightLean,
    ], item('flat', x: rightContact, width: 80, height: 40))!;
    expect(besideRight.placements['flat']!.left, closeTo(rightContact, 1e-9));
    expect(
      besideRight.placements['flat']!.left,
      lessThan(rightLean.x + rightLean.width - 20),
    );
    expect(besideRight.placements['flat']!.bottom, 300);
    expect(
      drop([
        rightLean,
      ], item('flat', x: rightContact - .01, width: 80, height: 40)),
      isNull,
    );
    expectSupported(besideLeft);
    expectSupported(besideRight);
  });

  test('legacy restoration finds actual sloped contact without reverting to AABB gaps', () {
    final contact = 100 + 44 * math.cos(.17) + 40 * math.tan(.17);
    final result = settle([
      lean('lean', x: 100, angle: .17),
      item('flat', x: contact - 2, y: 260, width: 80, height: 40, order: 1),
    ]);
    expect(result.placements['flat']!.left, closeTo(contact, 1e-6));
    expect(result.placements['flat']!.bottom, 300);
    expectSupported(result);
  });

  test(
    'tight silhouette placement survives normalized JSON coordinate roundtrip',
    () {
      const width = 543.25;
      final first = lean('a', x: 103.125);
      final second = lean('b', x: first.x + 44 / math.cos(.17), order: 1);
      final original = settle([first, second], width: width);
      final saved = jsonDecode(
        jsonEncode([
          for (final body in [first, second])
            {
              'id': body.id,
              'x': original.placements[body.id]!.left / (width - body.width),
              'y': original.placements[body.id]!.top / 8192,
              'order': body.order,
            },
        ]),
      ) as List;
      final reopened = settle([
        for (final row in saved)
          item(
            row['id'] as String,
            x: (row['x'] as num).toDouble() * (width - first.width),
            y: (row['y'] as num).toDouble() * 8192,
            width: first.width,
            height: first.height,
            order: (row['order'] as num).toDouble(),
            shape: rotatedShelfFootprint(width: 44, height: 176, radians: -.17),
            contactX: first.contactX,
            canSupport: false,
          ),
      ], width: width);
      expect(reopened.fitsAll, isTrue);
      for (final id in ['a', 'b']) {
        expect(
          reopened.placements[id]!.left,
          closeTo(original.placements[id]!.left, 1e-9),
        );
        expect(
          reopened.placements[id]!.top,
          closeTo(original.placements[id]!.top, 1e-9),
        );
      }
      expectSupported(reopened, width: width);
    },
  );

  test(
    'invalid padded, concave and non-finite collision shapes are rejected',
    () {
      final result = settle([
        item(
          'padding',
          width: 80,
          height: 60,
          shape: const [
            ShelfPhysicsPoint(1, 0),
            ShelfPhysicsPoint(80, 0),
            ShelfPhysicsPoint(80, 60),
            ShelfPhysicsPoint(1, 60),
          ],
        ),
        item(
          'concave',
          width: 80,
          height: 60,
          shape: const [
            ShelfPhysicsPoint(0, 0),
            ShelfPhysicsPoint(80, 0),
            ShelfPhysicsPoint(40, 30),
            ShelfPhysicsPoint(80, 60),
            ShelfPhysicsPoint(0, 60),
          ],
        ),
        item(
          'nan',
          shape: const [
            ShelfPhysicsPoint(0, 0),
            ShelfPhysicsPoint(80, 0),
            ShelfPhysicsPoint(double.nan, 60),
          ],
        ),
      ]);
      expect(result.placements, isEmpty);
      expect(result.rejectedIds, {'padding', 'concave', 'nan'});
    },
  );

  test('floating requests rest on the board at the exact free x', () {
    final result = settle([item('book', x: 43.375, y: 12)]);
    expect(result.fitsAll, isTrue);
    expect(result.placements['book']!.left, 43.375);
    expect(result.placements['book']!.top, 240);
    expect(result.placements['book']!.bottom, 300);
    expectSupported(result);
  });

  test('upright book rests on a flat book with exact contact', () {
    final result = settle([
      item('flat', x: 30, y: 270, width: 160, height: 30),
      item('upright', x: 43.375, y: 60, width: 45, height: 140),
    ]);
    expect(result.placements['flat']!.bottom, 300);
    expect(result.placements['upright']!.bottom, 270);
    expect(result.placements['upright']!.left, 43.375);
    expectSupported(result);
  });

  test('flat stacks retain ordering and have no gaps', () {
    final result = settle([
      for (var i = 0; i < 4; i++)
        item('$i', x: 80, y: 270 - i * 30, width: 160, height: 30),
    ]);
    for (var i = 0; i < 4; i++) {
      expect(result.placements['$i']!.bottom, 300 - i * 30);
    }
    expectSupported(result);
  });

  test('a narrow support cannot suspend a wide flat book', () {
    final result = drop([
      item('narrow', x: 90, width: 30, height: 180),
    ], item('wide', width: 200, height: 35));
    expect(result, isNull);
  });

  test('central half-width support is stable but an edge balance is not', () {
    final balanced = drop([
      item('base', x: 50, width: 100, height: 50),
    ], item('wide', width: 200, height: 35));
    expect(balanced, isNotNull);
    expect(balanced!.placements['wide']!.bottom, 250);
    expectSupported(balanced);
    final tipped = drop([
      item('base', width: 100, height: 50),
      item('distant', x: 300, width: 50, height: 50),
    ], item('wide', width: 200, height: 35));
    expect(tipped, isNull);
  });

  test('two equal-height supports can carry a bridge with a gap', () {
    final result = drop([
      item('left', width: 60, height: 100),
      item('right', x: 140, width: 60, height: 100),
    ], item('bridge', width: 200, height: 30));
    expect(result, isNotNull);
    expect(result!.placements['bridge']!.bottom, 200);
    expectSupported(result);
  });

  test('lower neighboring books do not count as contact support', () {
    expect(
      drop([
        item('left', width: 60, height: 100),
        item('right', x: 140, width: 60, height: 80),
      ], item('bridge', width: 200, height: 30)),
      isNull,
    );
  });

  test('removing a support settles the previously supported book', () {
    final base = item('base', y: 250, width: 100, height: 50);
    final upper = item('upper', y: 200, width: 100, height: 50);
    expect(settle([base, upper]).placements['upper']!.bottom, 250);
    final removed = settle([upper]);
    expect(removed.placements['upper']!.bottom, 300);
    expectSupported(removed);
  });

  test('reposing a support recomputes contact using the new footprint', () {
    final upper = item('upper', y: 200, width: 90, height: 50);
    final flat = settle([item('base', y: 270, width: 160, height: 30), upper]);
    final upright = settle([
      item('base', y: 270, width: 100, height: 140),
      upper,
    ]);
    expect(flat.placements['upper']!.bottom, 270);
    expect(upright.placements['upper']!.bottom, 160);
    expectSupported(upright);
  });

  test('a ceiling-full shelf rejects extra items without stretching', () {
    final books = [
      for (var i = 0; i < 4; i++)
        item('$i', y: 8192, width: 100, height: 100, order: i.toDouble()),
    ];
    final result = settle(books, width: 100);
    expect(result.rejectedIds, {'3'});
    expect(result.placements.length, 3);
    expect(result.placements['2']!.top, 0);
    expect(drop(books.take(3).toList(), books[3], width: 100), isNull);
    expectSupported(result, width: 100);
  });

  test('explicit drops reject out-of-bounds x and keep exact boundary x', () {
    expect(drop([], item('a', x: -.001), width: 300), isNull);
    expect(drop([], item('a', x: 220.001), width: 300), isNull);
    final result = drop([], item('a', x: 220, y: -999), width: 300)!;
    expect(result.placements['a']!.right, 300);
    expect(result.placements['a']!.bottom, 300);
    expectSupported(result, width: 300);
  });

  test('restoration clamps old x into different fixed canvas widths', () {
    for (final width in [220.0, 400.0, 900.0]) {
      final left = settle([item('a', x: -500)], width: width);
      final right = settle([item('a', x: 4000)], width: width);
      expect(left.placements['a']!.left, 0);
      expect(right.placements['a']!.right, width);
      expectSupported(right, width: width);
    }
  });

  test('legacy huge y and enumeration order cannot enlarge/change a shelf', () {
    final books = [
      item('a', x: 50, y: 8192, height: 80, order: 0),
      item('b', x: 50, y: 1e300, height: 80, order: 1),
      item('c', x: 50, y: 4096, height: 80, order: 2),
    ];
    final forward = settle(books);
    final reverse = settle(books.reversed.toList());
    for (final id in ['a', 'b', 'c']) {
      expect(forward.placements[id]!.top, reverse.placements[id]!.top);
      expect(forward.placements[id]!.left, reverse.placements[id]!.left);
    }
    expect(forward.placements['a']!.bottom, 300);
    expect(forward.placements['c']!.top, 60);
    expectSupported(forward);
  });

  test('legacy overlap moves to the nearest gap without a placement grid', () {
    final obstacle = item('tall', x: 100, y: 20, width: 60, height: 280);
    final left = settle([obstacle, item('new', x: 95, width: 50, height: 100)]);
    expect(left.placements['new']!.left, 50);
    final right = settle([
      obstacle,
      item('new', x: 130.25, width: 50, height: 100),
    ]);
    expect(right.placements['new']!.left, 160);
    expectSupported(left);
    expectSupported(right);
    // A deliberate invalid drop must not apply the restore-only side movement.
    expect(
      drop([obstacle], item('new', x: 95, width: 50, height: 100)),
      isNull,
    );
  });

  test('restore finds the nearest sufficiently balanced support position', () {
    final result = settle([
      item('base', x: 100, y: 250, width: 100, height: 50),
      item('wide', x: 125, width: 180, height: 80),
    ]);
    expect(result.placements['wide']!.left, closeTo(109, 1e-6));
    expect(result.placements['wide']!.bottom, 250);
    expectSupported(result);
  });

  test(
    'moving a support settles its old stack before dropping it elsewhere',
    () {
      final original = [
        item('base', y: 250, width: 100, height: 50),
        item('upper', y: 200, width: 100, height: 50),
      ];
      final result = drop(
        original,
        item('base', x: 200, width: 100, height: 50),
      )!;
      expect(result.placements.keys.toSet(), {'base', 'upper'});
      expect(result.placements['upper']!.bottom, 300);
      expect(result.placements['base']!.left, 200);
      expect(original.first.x, 0);
      expectSupported(result);
    },
  );

  test('series boxes sit on the board and cannot be dropped on books', () {
    final result = settle([
      item('book', y: 9000, width: 50, height: 150),
      item('series', width: 180, height: 268, floorOnly: true),
    ]);
    expect(result.placements['series']!.bottom, 300);
    expect(result.placements['book']!.left, 180);
    expect(result.placements['book']!.bottom, 300);
    expectSupported(result);
    expect(
      drop([
        item('book', width: 100, height: 100),
      ], item('series', width: 80, height: 180, floorOnly: true)),
      isNull,
    );
  });

  test('leaning books use their actual rotated footprint at floor contact', () {
    const angle = .21;
    final footprintWidth = 70 * math.cos(angle) + 180 * math.sin(angle);
    final footprintHeight = 180 * math.cos(angle) + 70 * math.sin(angle);
    final result = settle([
      item('lean', x: 21.125, width: footprintWidth, height: footprintHeight),
    ]);
    final lean = result.placements['lean']!;
    expect(lean.left, 21.125);
    expect(lean.width, footprintWidth);
    expect(lean.bottom, 300);
    expectSupported(result);
  });

  test('a leaning book bottom corner must touch its actual support', () {
    final base = item('base', x: 80, width: 120, height: 50);
    expect(
      drop(
        [base],
        item('lean', width: 200, height: 100, contactX: 15, canSupport: false),
      ),
      isNull,
    );
    final valid = drop(
      [base],
      item('lean', width: 200, height: 100, contactX: 100, canSupport: false),
    )!;
    expect(valid.placements['lean']!.bottom, 250);
    expectSupported(valid);
  });

  test(
    'a leaning top does not support books on its empty bounding-box corners',
    () {
      final lean = item('lean', width: 120, height: 180, canSupport: false);
      expect(drop([lean], item('upper', x: 20, width: 60, height: 30)), isNull);
      final restored = settle([
        item('lean', y: 120, width: 120, height: 180, canSupport: false),
        item('upper', x: 20, width: 60, height: 30),
      ]);
      expect(restored.placements['upper']!.left, 120);
      expect(restored.placements['upper']!.bottom, 300);
      expectSupported(restored);
    },
  );

  test(
    'invalid footprints and duplicate ids are reported without overwriting',
    () {
      final result = settle([
        item('duplicate'),
        item('duplicate', x: 100),
        item('nan', x: double.nan),
        item('tall', height: 301),
        item('wide', width: 401),
        item('negative', width: -1),
        item('valid', x: 200),
      ]);
      expect(result.placements.keys, ['valid']);
      expect(result.rejectedIds, {
        'duplicate',
        'nan',
        'tall',
        'wide',
        'negative',
      });
      expect(() => result.placements.clear(), throwsUnsupportedError);
      expect(() => result.rejectedIds.clear(), throwsUnsupportedError);
      expect(() => settle([], width: 0), throwsArgumentError);
      expect(
        () => settleShelf(
          width: 400,
          height: 300,
          items: [],
          minSupportFraction: 1.1,
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'mixed deterministic legacy layouts never overlap, float, or overflow',
    () {
      final random = math.Random(139);
      for (var run = 0; run < 24; run++) {
        final width = 220.0 + random.nextInt(500);
        final bodies = [
          for (var i = 0; i < 14; i++)
            item(
              '$i',
              x: random.nextDouble() * width * 1.3 - 30,
              y: random.nextDouble() * 8192,
              width: 30.0 + random.nextInt(100),
              height: 20.0 + random.nextInt(170),
              order: i.toDouble(),
            ),
        ];
        final result = settle(bodies, width: width);
        expect(
          result.placements.length + result.rejectedIds.length,
          bodies.length,
        );
        expectSupported(result, width: width);
      }
    },
  );
}
