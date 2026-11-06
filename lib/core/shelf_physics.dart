import 'dart:math' as math;

class ShelfPhysicsPoint {
  const ShelfPhysicsPoint(this.x, this.y);
  final double x, y;
}

/// Actual corners of a rotated book, translated into its tight local AABB.
/// No collision padding is added. Flutter's positive clockwise screen rotation
/// uses the same coordinate convention.
List<ShelfPhysicsPoint> rotatedShelfFootprint({
  required double width,
  required double height,
  required double radians,
}) {
  if (!width.isFinite ||
      !height.isFinite ||
      !radians.isFinite ||
      width <= 0 ||
      height <= 0) {
    throw ArgumentError('Invalid rotated book dimensions');
  }
  final c = math.cos(radians), s = math.sin(radians);
  final boxWidth = width * c.abs() + height * s.abs();
  final boxHeight = height * c.abs() + width * s.abs();
  return List.unmodifiable([
    for (final corner in [
      (-width / 2, -height / 2),
      (width / 2, -height / 2),
      (width / 2, height / 2),
      (-width / 2, height / 2),
    ])
      ShelfPhysicsPoint(
        boxWidth / 2 + c * corner.$1 - s * corner.$2,
        boxHeight / 2 + s * corner.$1 + c * corner.$2,
      ),
  ]);
}

/// A book footprint or a fixed-size series container, in shelf-local pixels.
///
/// [y] is a requested top edge used to reconstruct bottom-to-top stacking order.
/// Actual positions always settle under gravity. A leaning book should supply
/// the width and height of its rotated bounding box.
class ShelfPhysicsItem {
  const ShelfPhysicsItem({
    required this.id,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.order = 0,
    this.floorOnly = false,
    this.contactX,
    this.canSupport = true,
    this.shape = const [],
  });

  final String id;
  final double x, y, width, height, order;

  /// Series containers can require direct contact with the shelf board.
  final bool floorOnly;

  /// A leaning footprint's actual bottom corner, relative to its left edge.
  /// When present this point must touch an actual supporting interval.
  final double? contactX;

  /// False for sloping tops: their bounding-box corners cannot carry a book.
  final bool canSupport;

  /// Tight convex local footprint. Empty means the full width × height box.
  /// Its empty AABB corners do not block neighboring books.
  final List<ShelfPhysicsPoint> shape;
}

class ShelfPhysicsRect {
  const ShelfPhysicsRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.canSupport = true,
    this.shape = const [],
  });

  final double left, top, width, height;
  final bool canSupport;
  final List<ShelfPhysicsPoint> shape;
  double get right => left + width;
  double get bottom => top + height;
}

class ShelfPhysicsResult {
  ShelfPhysicsResult({
    required Map<String, ShelfPhysicsRect> placements,
    Set<String> rejectedIds = const {},
  }) : placements = Map.unmodifiable(placements),
       rejectedIds = Set.unmodifiable(rejectedIds);

  final Map<String, ShelfPhysicsRect> placements;

  /// Items that cannot fit are reported, never clipped or overlapped.
  final Set<String> rejectedIds;
  bool get fitsAll => rejectedIds.isEmpty;
}

// A millionth of a logical pixel only absorbs transform/serialization rounding.
// It is far smaller than a display pixel and never creates a visible overlap.
const _epsilon = 1e-6;

/// Restores a layout into a fixed-size shelf without overlapping or floating.
///
/// Valid requested horizontal positions are preserved exactly. Invalid old
/// positions are clamped and, when necessary, moved to the nearest supported
/// horizontal position. Ties choose the leftmost position. Old oversized [y]
/// values are clamped for ordering; they never enlarge the shelf.
///
/// Lower requested bottoms settle first, followed by [ShelfPhysicsItem.order]
/// and id. Floor-only containers settle before books. Input enumeration order
/// therefore cannot change the result. Removing a support or changing a
/// footprint simply requires another call with the remaining/new items.
ShelfPhysicsResult settleShelf({
  required double width,
  required double height,
  required Iterable<ShelfPhysicsItem> items,
  double minSupportFraction = .5,
}) {
  _validateContainer(width, height, minSupportFraction);
  final input = items.toList();
  final counts = <String, int>{};
  for (final item in input) {
    counts.update(item.id, (count) => count + 1, ifAbsent: () => 1);
  }
  final rejected = <String>{};
  final pending = <ShelfPhysicsItem>[];
  for (final item in input) {
    if (counts[item.id] != 1 || !_validItem(item, width, height)) {
      rejected.add(item.id);
    } else {
      pending.add(item);
    }
  }
  double desiredBottom(ShelfPhysicsItem item) =>
      (item.y.clamp(-height, height) + item.height).clamp(0, height);
  pending.sort((a, b) {
    if (a.floorOnly != b.floorOnly) return a.floorOnly ? -1 : 1;
    final vertical = desiredBottom(b).compareTo(desiredBottom(a));
    if (vertical != 0) return vertical;
    final order = a.order.compareTo(b.order);
    return order != 0 ? order : a.id.compareTo(b.id);
  });
  final placements = <String, ShelfPhysicsRect>{};
  for (final item in pending) {
    final placed = _restoreItem(
      item,
      width,
      height,
      placements.values.toList(),
      minSupportFraction,
    );
    if (placed == null) {
      rejected.add(item.id);
    } else {
      placements[item.id] = placed;
    }
  }
  return ShelfPhysicsResult(placements: placements, rejectedIds: rejected);
}

/// Tries a deliberate drop without horizontal snapping or reordering.
///
/// The source id is removed before settling the other items, so books formerly
/// resting on it fall down. The candidate takes the lowest supported position
/// at its exact x whose actual silhouette does not intersect another book.
/// [ShelfPhysicsItem.y] cannot suspend it in midair or force an intersection.
/// A null result means the entire drop must be rejected without committing any
/// returned positions. A successful result contains every existing item and the
/// candidate. This function does not mutate its inputs.
///
/// Optional [snapDistance] attracts deliberate pointer drops to exact wall,
/// neighboring silhouette, or supported stack edges within that many pixels.
/// The default is strict: no horizontal adjustment except numerical rounding.
ShelfPhysicsResult? tryDropShelf({
  required double width,
  required double height,
  required Iterable<ShelfPhysicsItem> items,
  required ShelfPhysicsItem candidate,
  double minSupportFraction = .5,
  double snapDistance = 0,
}) {
  _validateContainer(width, height, minSupportFraction);
  if (!snapDistance.isFinite || snapDistance < 0) {
    throw ArgumentError('Snap distance must be finite and non-negative');
  }
  final tolerance = math.max(_epsilon, snapDistance);
  if (!_validItem(candidate, width, height) ||
      candidate.x < -tolerance ||
      candidate.x > width - candidate.width + tolerance) {
    return null;
  }
  final existing = settleShelf(
    width: width,
    height: height,
    items: items.where((item) => item.id != candidate.id),
    minSupportFraction: minSupportFraction,
  );
  if (!existing.fitsAll) return null;
  final placed = existing.placements.values.toList();
  final maxX = math.max(0.0, width - candidate.width);
  final snapped = snapDistance > 0
      ? _snapDrop(
          candidate,
          maxX,
          height,
          placed,
          minSupportFraction,
          snapDistance,
        )
      : null;
  final dropped =
      snapped ??
      (candidate.x < -_epsilon || candidate.x > maxX + _epsilon
          ? null
          : _atX(
              candidate,
              candidate.x.clamp(0.0, maxX),
              height,
              placed,
              minSupportFraction,
            ));
  if (dropped == null) return null;
  return ShelfPhysicsResult(
    placements: {...existing.placements, candidate.id: dropped},
  );
}

ShelfPhysicsRect? _snapDrop(
  ShelfPhysicsItem item,
  double maxX,
  double floor,
  List<ShelfPhysicsRect> placed,
  double minimum,
  double distance,
) {
  ShelfPhysicsRect? best;
  var nearest = double.infinity;
  void consider(double x, {double? bottom}) {
    if (!x.isFinite || x < -_epsilon || x > maxX + _epsilon) return;
    x = x.clamp(0.0, maxX);
    final delta = (x - item.x).abs();
    if (delta > distance + _epsilon || delta > nearest + _epsilon) return;
    final rect = _atX(item, x, floor, placed, minimum);
    if (rect == null ||
        bottom != null && (rect.bottom - bottom).abs() > _epsilon) {
      return;
    }
    if (best == null ||
        delta < nearest - _epsilon ||
        (delta - nearest).abs() <= _epsilon && x < best!.left) {
      best = rect;
      nearest = delta;
    }
  }

  consider(0);
  consider(maxX);
  final levels = _landingLevels(item, floor, placed);
  for (final other in placed) {
    for (final bottom in levels) {
      final interval = _collisionInterval(
        item,
        math.max(0, bottom - item.height),
        other,
      );
      if (interval != null) {
        consider(interval.$1, bottom: bottom);
        consider(interval.$2, bottom: bottom);
      }
    }
    if (!item.floorOnly) {
      if (_topSpan(other) case final support?) {
        consider(support.$1, bottom: other.top);
        consider(support.$2 - item.width, bottom: other.top);
      }
    }
  }
  return best;
}

void _validateContainer(double width, double height, double support) {
  if (!width.isFinite ||
      !height.isFinite ||
      width <= 0 ||
      height <= 0 ||
      !support.isFinite ||
      support <= 0 ||
      support > 1) {
    throw ArgumentError('Shelf dimensions and support fraction are invalid');
  }
}

bool _validItem(ShelfPhysicsItem item, double width, double height) =>
    item.id.isNotEmpty &&
    item.x.isFinite &&
    item.y.isFinite &&
    item.width.isFinite &&
    item.height.isFinite &&
    item.order.isFinite &&
    (item.contactX == null ||
        item.contactX!.isFinite &&
            item.contactX! >= 0 &&
            item.contactX! <= item.width) &&
    item.width > 0 &&
    item.height > 0 &&
    item.width <= width + _epsilon &&
    item.height <= height + _epsilon &&
    _validShape(item);

bool _validShape(ShelfPhysicsItem item) {
  final points = item.shape;
  if (points.isEmpty) return true;
  if (points.length < 3 || points.length > 12) return false;
  var left = double.infinity, top = double.infinity;
  var right = double.negativeInfinity, bottom = double.negativeInfinity;
  for (final point in points) {
    if (!point.x.isFinite || !point.y.isFinite) return false;
    left = math.min(left, point.x);
    right = math.max(right, point.x);
    top = math.min(top, point.y);
    bottom = math.max(bottom, point.y);
  }
  if (left.abs() > _epsilon ||
      top.abs() > _epsilon ||
      (right - item.width).abs() > _epsilon ||
      (bottom - item.height).abs() > _epsilon) {
    return false;
  }
  var orientation = 0;
  for (var i = 0; i < points.length; i++) {
    final a = points[i], b = points[(i + 1) % points.length];
    final dx = b.x - a.x, dy = b.y - a.y;
    final length = math.sqrt(dx * dx + dy * dy);
    if (length <= _epsilon) return false;
    // Every vertex must lie on the same side of every edge. This also rejects
    // self-intersecting star polygons, not just locally concave turns.
    for (final point in points) {
      final side = (dx * (point.y - a.y) - dy * (point.x - a.x)) / length;
      if (side.abs() <= _epsilon) continue;
      final sign = side > 0 ? 1 : -1;
      if (orientation != 0 && sign != orientation) return false;
      orientation = sign;
    }
  }
  return orientation != 0;
}

List<ShelfPhysicsPoint> _points(ShelfPhysicsRect rect) => [
  if (rect.shape.isEmpty) ...[
    ShelfPhysicsPoint(rect.left, rect.top),
    ShelfPhysicsPoint(rect.right, rect.top),
    ShelfPhysicsPoint(rect.right, rect.bottom),
    ShelfPhysicsPoint(rect.left, rect.bottom),
  ] else
    for (final point in rect.shape)
      ShelfPhysicsPoint(rect.left + point.x, rect.top + point.y),
];

Iterable<ShelfPhysicsPoint> _axes(List<ShelfPhysicsPoint> points) sync* {
  for (var i = 0; i < points.length; i++) {
    final a = points[i], b = points[(i + 1) % points.length];
    final dx = b.x - a.x, dy = b.y - a.y;
    final length = math.sqrt(dx * dx + dy * dy);
    yield ShelfPhysicsPoint(-dy / length, dx / length);
  }
}

(double, double) _projection(
  List<ShelfPhysicsPoint> points,
  ShelfPhysicsPoint axis,
) {
  var low = double.infinity, high = double.negativeInfinity;
  for (final point in points) {
    final value = point.x * axis.x + point.y * axis.y;
    low = math.min(low, value);
    high = math.max(high, value);
  }
  return (low, high);
}

/// True only for interior overlap; exact side/corner contact is allowed.
bool shelfFootprintsOverlap(ShelfPhysicsRect a, ShelfPhysicsRect b) {
  if (math.min(a.right, b.right) - math.max(a.left, b.left) <= _epsilon ||
      math.min(a.bottom, b.bottom) - math.max(a.top, b.top) <= _epsilon) {
    return false;
  }
  if (a.shape.isEmpty && b.shape.isEmpty) return true;
  final ap = _points(a), bp = _points(b);
  for (final axis in [..._axes(ap), ..._axes(bp)]) {
    final aa = _projection(ap, axis), bb = _projection(bp, axis);
    if (math.min(aa.$2, bb.$2) - math.max(aa.$1, bb.$1) <= _epsilon) {
      return false;
    }
  }
  return true;
}

(double, double)? _topSpan(ShelfPhysicsRect rect) {
  if (!rect.canSupport) return null;
  if (rect.shape.isEmpty) return (rect.left, rect.right);
  final xs = [
    for (final point in rect.shape)
      if (point.y.abs() <= _epsilon) point.x,
  ];
  if (xs.length < 2) return null;
  final left = xs.reduce(math.min), right = xs.reduce(math.max);
  return right - left <= _epsilon
      ? null
      : (rect.left + left, rect.left + right);
}

List<double> _landingLevels(
  ShelfPhysicsItem item,
  double floor,
  List<ShelfPhysicsRect> placed,
) => <double>{
  floor,
  if (!item.floorOnly)
    for (final other in placed)
      if (_topSpan(other) != null && other.top + _epsilon >= item.height)
        other.top,
}.toList()..sort((a, b) => b.compareTo(a));

/// Horizontal interval of real polygon intersection at a fixed vertical level.
/// Its endpoints are exact silhouette contacts, suitable for gap restoration.
(double, double)? _collisionInterval(
  ShelfPhysicsItem item,
  double top,
  ShelfPhysicsRect other,
) {
  final a = _points(
    ShelfPhysicsRect(
      left: 0,
      top: top,
      width: item.width,
      height: item.height,
      shape: item.shape,
    ),
  );
  final b = _points(other);
  var low = double.negativeInfinity, high = double.infinity;
  for (final axis in [..._axes(a), ..._axes(b)]) {
    final aa = _projection(a, axis), bb = _projection(b, axis);
    if (axis.x.abs() <= 1e-12) {
      if (math.min(aa.$2, bb.$2) - math.max(aa.$1, bb.$1) <= _epsilon) {
        return null;
      }
      continue;
    }
    final first = (bb.$1 - aa.$2) / axis.x;
    final second = (bb.$2 - aa.$1) / axis.x;
    low = math.max(low, math.min(first, second));
    high = math.min(high, math.max(first, second));
    if (low >= high) return null;
  }
  return (low, high);
}

List<(double, double)> _supportAt(
  double bottom,
  List<ShelfPhysicsRect> placed,
  double x,
  double width,
) {
  final intervals = [
    for (final other in placed)
      if ((other.top - bottom).abs() <= _epsilon)
        if (_topSpan(other) case final span?)
          if (math.min(x + width, span.$2) - math.max(x, span.$1) > _epsilon)
            span,
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  final merged = <(double, double)>[];
  for (final interval in intervals) {
    if (merged.isNotEmpty && interval.$1 <= merged.last.$2 + _epsilon) {
      final previous = merged.removeLast();
      merged.add((previous.$1, math.max(previous.$2, interval.$2)));
    } else {
      merged.add(interval);
    }
  }
  return merged;
}

double _coverage(List<(double, double)> support, double x, double width) =>
    support.fold(
      0,
      (sum, span) =>
          sum +
          math.max(0, math.min(x + width, span.$2) - math.max(x, span.$1)),
    );

// Avoid balancing a book with its center exactly on the end of a support.
double _balanceMargin(double width) => math.min(1, width * .025);

(double, double)? _contactSpan(ShelfPhysicsItem item) {
  if (item.contactX != null) return (item.contactX!, item.contactX!);
  if (item.shape.isEmpty) return null;
  final xs = [
    for (final point in item.shape)
      if ((point.y - item.height).abs() <= _epsilon) point.x,
  ];
  return (xs.reduce(math.min), xs.reduce(math.max));
}

ShelfPhysicsRect? _atX(
  ShelfPhysicsItem item,
  double x,
  double floor,
  List<ShelfPhysicsRect> placed,
  double minimum,
) {
  for (final bottom in _landingLevels(item, floor, placed)) {
    final rect = ShelfPhysicsRect(
      left: x,
      top: math.max(0, bottom - item.height),
      width: item.width,
      height: item.height,
      canSupport: item.canSupport,
      shape: List.unmodifiable(item.shape),
    );
    if (placed.any((other) => shelfFootprintsOverlap(rect, other))) continue;
    if ((bottom - floor).abs() > _epsilon) {
      final support = _supportAt(bottom, placed, x, item.width);
      final center = x + item.width / 2;
      final margin = _balanceMargin(item.width);
      final contact = _contactSpan(item);
      if (support.isEmpty ||
          _coverage(support, x, item.width) + _epsilon < item.width * minimum ||
          center < support.first.$1 + margin - _epsilon ||
          center > support.last.$2 - margin + _epsilon ||
          contact != null &&
              !support.any(
                (span) =>
                    x + contact.$2 >= span.$1 - _epsilon &&
                    x + contact.$1 <= span.$2 + _epsilon,
              )) {
        continue;
      }
    }
    return rect;
  }
  return null;
}

ShelfPhysicsRect? _restoreItem(
  ShelfPhysicsItem item,
  double width,
  double floor,
  List<ShelfPhysicsRect> placed,
  double minimum,
) {
  final maxX = math.max(0.0, width - item.width);
  final requested = item.x.clamp(0.0, maxX);
  final direct = _atX(item, requested, floor, placed, minimum);
  if (direct != null) return direct;

  // Between these critical x values actual collisions are unchanged and support
  // coverage is linear. Polygon contact boundaries include the empty triangles
  // beside a leaning spine, instead of forcing a gap as wide as its full AABB.
  final levels = _landingLevels(item, floor, placed);
  final edges = <double>{0, maxX};
  for (final other in placed) {
    for (final edge in [
      other.left - item.width,
      other.left,
      other.right - item.width,
      other.right,
    ]) {
      edges.add(edge.clamp(0, maxX));
    }
    final support = _topSpan(other);
    if (support != null) {
      for (final edge in [
        support.$1 - item.width,
        support.$1,
        support.$2 - item.width,
        support.$2,
      ]) {
        edges.add(edge.clamp(0.0, maxX));
      }
    }
    for (final bottom in levels) {
      final interval = _collisionInterval(
        item,
        math.max(0, bottom - item.height),
        other,
      );
      if (interval != null) {
        if (interval.$1.isFinite) edges.add(interval.$1.clamp(0.0, maxX));
        if (interval.$2.isFinite) edges.add(interval.$2.clamp(0.0, maxX));
      }
    }
  }
  final sorted = edges.toList()..sort();
  ShelfPhysicsRect? best;
  var distance = double.infinity;
  void consider(double x) {
    final delta = (x - requested).abs();
    if (delta > distance + _epsilon) return;
    final result = _atX(item, x, floor, placed, minimum);
    if (result != null &&
        (best == null ||
            delta < distance - _epsilon ||
            (delta - distance).abs() <= _epsilon && x < best!.left)) {
      best = result;
      distance = delta;
    }
  }

  // Exact contact boundaries also expose floor gaps next to a tall book.
  for (final edge in sorted) {
    consider(edge);
  }
  for (var i = 0; i + 1 < sorted.length; i++) {
    final low = sorted[i], high = sorted[i + 1];
    if (high - low <= _epsilon) continue;
    final middle = low + (high - low) / 2;
    for (final bottom in levels) {
      var from = low, to = high;
      List<(double, double)>? contactSpans;
      if (bottom != floor) {
        final support = _supportAt(bottom, placed, middle, item.width);
        if (support.isEmpty) continue;
        final contact = _contactSpan(item);
        if (contact != null) {
          contactSpans = [
            for (final span in support)
              (span.$1 - contact.$2, span.$2 - contact.$1),
          ];
        }
        final margin = _balanceMargin(item.width);
        from = math.max(from, support.first.$1 + margin - item.width / 2);
        to = math.min(to, support.last.$2 - margin - item.width / 2);
        final coverageLow = _coverage(support, low, item.width);
        final coverageHigh = _coverage(support, high, item.width);
        final slope = (coverageHigh - coverageLow) / (high - low);
        final required = item.width * minimum;
        if (slope.abs() <= _epsilon) {
          if (coverageLow + _epsilon < required) continue;
        } else {
          final threshold = low + (required - coverageLow) / slope;
          if (slope > 0) {
            from = math.max(from, threshold);
          } else {
            to = math.min(to, threshold);
          }
        }
      }
      if (from > to) continue;
      for (final span in contactSpans ?? [(from, to)]) {
        final start = math.max(from, span.$1);
        final end = math.min(to, span.$2);
        if (start > end) continue;
        consider(requested.clamp(start, end));
        // An endpoint can touch an additional, taller body. The open interval still
        // has a supported solution, so test its nearest numerical interior too.
        final inset = math.min(_epsilon * 4, (end - start) / 4);
        if (inset > 0) consider(requested.clamp(start + inset, end - inset));
      }
    }
  }
  return best;
}
