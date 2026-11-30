import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'window_appearance.dart';

/// A small screwed-on brass plate mounted on the shelf's front plank.
class ShelfNameplate extends StatelessWidget {
  const ShelfNameplate({super.key, required this.label, this.onPressed});
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(3),
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          for (final color in const [
            Color(0xffc7b58c),
            Color(0xffb1a079),
            Color(0xffd1c4a3),
          ])
            WindowAppearance.of(context).background(color),
        ],
      ),
      border: Border.all(
        color: WindowAppearance.of(context).background(const Color(0xff79603b)),
        width: .7,
      ),
      boxShadow: [
        BoxShadow(
          color: WindowAppearance.of(context)
              .background(const Color(0x553b2a18)),
          offset: const Offset(0, 1),
          blurRadius: 1,
        ),
      ],
    ),
    child: Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(3),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _PlateScrew(),
              const SizedBox(width: 9),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: WindowAppearance.of(context)
                        .foreground(const Color(0xff3a2c1c)),
                    fontSize: 12,
                    fontFamily: 'SimSun',
                    letterSpacing: .8,
                    fontWeight: FontWeight.w600,
                    height: 1.1,
                  ),
                ),
              ),
              const SizedBox(width: 9),
              const _PlateScrew(),
            ],
          ),
        ),
      ),
    ),
  );
}

class _PlateScrew extends StatelessWidget {
  const _PlateScrew();
  @override
  Widget build(BuildContext context) => Container(
    width: 4,
    height: 4,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        colors: [
          WindowAppearance.of(context).background(const Color(0xffeee0b9)),
          WindowAppearance.of(context).background(const Color(0xff6f5833)),
        ],
      ),
    ),
    child: Center(
      child: Container(
        width: 2.5,
        height: .6,
        color: WindowAppearance.of(context).background(const Color(0xff66512e)),
      ),
    ),
  );
}

/// Quiet wood tones with distinct back, end-grain and front planes.
@immutable
class ShelfWoodPalette {
  const ShelfWoodPalette._({
    required this.back,
    required this.front,
    required this.top,
    required this.edge,
    required this.highlight,
    required this.grain,
    required this.shadow,
  });

  factory ShelfWoodPalette.forBrightness(
    Brightness brightness, {
    bool walnut = false,
  }) {
    if (brightness == Brightness.dark) {
      return walnut ? _walnutDark : _oakDark;
    }
    return walnut ? _walnut : _oak;
  }

  final Color back, front, top, edge, highlight, grain, shadow;

  static const _oak = ShelfWoodPalette._(
    back: Color(0xffdacdb6),
    front: Color(0xffb69872),
    top: Color(0xffd3b994),
    edge: Color(0xff8d7051),
    highlight: Color(0xfff4e6cf),
    grain: Color(0xff795e44),
    shadow: Color(0x66382b1b),
  );
  static const _oakDark = ShelfWoodPalette._(
    back: Color(0xff514535),
    front: Color(0xff765a3c),
    top: Color(0xff96764f),
    edge: Color(0xff3f3023),
    highlight: Color(0xffc3a16f),
    grain: Color(0xff241c14),
    shadow: Color(0x9e0d0d09),
  );
  static const _walnut = ShelfWoodPalette._(
    back: Color(0xff9c8267),
    front: Color(0xff815d3e),
    top: Color(0xffa98259),
    edge: Color(0xff543c2b),
    highlight: Color(0xffdac09a),
    grain: Color(0xff493123),
    shadow: Color(0x7330261d),
  );
  static const _walnutDark = ShelfWoodPalette._(
    back: Color(0xff3e342b),
    front: Color(0xff59412f),
    top: Color(0xff795b3d),
    edge: Color(0xff2e251c),
    highlight: Color(0xffb38c5f),
    grain: Color(0xff171410),
    shadow: Color(0xa6090907),
  );
}

/// Paints behind [child] without adding padding, constraints or clipping it.
/// The caller reserves its own side-wall and upper-inset space.
class ShelfCabinetSurface extends StatelessWidget {
  const ShelfCabinetSurface({
    super.key,
    required this.child,
    required this.palette,
    this.sideWidth = 14,
    this.topInset = 10,
    this.seed = 0,
  });

  final Widget child;
  final ShelfWoodPalette palette;
  final double sideWidth, topInset;
  final int seed;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.passthrough,
    children: [
      Positioned.fill(
        child: IgnorePointer(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _CabinetPainter(
                palette,
                sideWidth,
                topInset,
                seed,
                WindowAppearance.of(context).background(Colors.white).a,
              ),
              isComplex: true,
            ),
          ),
        ),
      ),
      child,
    ],
  );
}

/// The solid upper surface starts at y=0. Books may meet that exact edge;
/// bevels and the front face consume this widget's height, never extra padding.
class ShelfPlank extends StatelessWidget {
  const ShelfPlank({
    super.key,
    required this.palette,
    this.height = 30,
    this.seed = 0,
  });

  final ShelfWoodPalette palette;
  final double height;
  final int seed;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: height,
    width: double.infinity,
    child: RepaintBoundary(
      child: CustomPaint(
        painter: _PlankPainter(
          palette,
          seed,
          WindowAppearance.of(context).background(Colors.white).a,
        ),
      ),
    ),
  );
}

/// Place behind a book, ending at its support line. It never changes the book's
/// own size; use a slightly wider width to expose the soft side contact.
class ShelfBookContactShadow extends StatelessWidget {
  const ShelfBookContactShadow({
    super.key,
    required this.palette,
    this.width,
    this.height = 8,
    this.strength = 1,
  });

  final ShelfWoodPalette palette;
  final double? width;
  final double height, strength;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: SizedBox(
      width: width,
      height: height,
      child: CustomPaint(
        painter: ShelfContactShadowPainter(
          color: WindowAppearance.of(context).background(palette.shadow),
          strength: strength,
        ),
      ),
    ),
  );
}

class ShelfContactShadowPainter extends CustomPainter {
  const ShelfContactShadowPainter({required this.color, this.strength = 1});

  final Color color;
  final double strength;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || strength <= 0) return;
    canvas.save();
    // Scaling the canvas makes a genuinely elliptical, smoothly fading shadow
    // with a small shader, without a blur filter or an offscreen saveLayer.
    canvas.scale(size.width, size.height);
    const area = Rect.fromLTWH(0, 0, 1, 1);
    canvas.drawOval(
      area,
      Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: (color.a * strength).clamp(0, 1)),
            color.withValues(alpha: (color.a * strength * .38).clamp(0, 1)),
            color.withValues(alpha: 0),
          ],
          stops: const [0, .55, 1],
        ).createShader(area),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(ShelfContactShadowPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strength != strength;
}

class _CabinetPainter extends CustomPainter {
  const _CabinetPainter(
    this.palette,
    this.sideWidth,
    this.topInset,
    this.seed,
    this.opacity,
  );

  final ShelfWoodPalette palette;
  final double sideWidth, topInset;
  final int seed;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || opacity <= 0) return;
    // Only the cabinet's paint is grouped. Books and nameplate text stay in
    // separate layers so background transparency never fades their text.
    if (opacity < 1) {
      canvas.saveLayer(
        Offset.zero & size,
        Paint()..color = Colors.white.withValues(alpha: opacity),
      );
    }
    _paintCabinet(canvas, size);
    if (opacity < 1) canvas.restore();
  }

  void _paintCabinet(Canvas canvas, Size size) {
    final outer = Offset.zero & size;
    final side = sideWidth.clamp(0.0, size.width / 3);
    final inset = topInset.clamp(0.0, size.height / 3);
    final back = Rect.fromLTRB(side, inset, size.width - side, size.height);
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(outer, const Radius.circular(6)));
    canvas.drawRect(outer, Paint()..color = palette.front);
    canvas.drawRect(back, Paint()..color = palette.back);

    // Veneer panels have slightly different tones. Their joints stay faint and
    // their fibers vary continuously, rather than repeating a stripe texture.
    final panels = math.max(1, (back.width / 175).round());
    final panelWidth = back.width / panels;
    for (var i = 0; i < panels; i++) {
      final panel = Rect.fromLTWH(
        back.left + panelWidth * i,
        back.top,
        panelWidth,
        back.height,
      );
      canvas.drawRect(
        panel,
        Paint()
          ..color = Color.lerp(
            palette.back,
            i.isEven ? palette.highlight : palette.edge,
            .018 + _noise(i, seed) * .027,
          )!,
      );
      _grain(canvas, panel, palette, seed + i * 17, vertical: true, spacing: 8);
      if (i > 0) {
        canvas.drawLine(
          panel.topLeft,
          panel.bottomLeft,
          Paint()
            ..color = palette.grain.withValues(alpha: .16)
            ..strokeWidth = .8,
        );
        canvas.drawLine(
          panel.topLeft + const Offset(1, 0),
          panel.bottomLeft + const Offset(1, 0),
          Paint()
            ..color = palette.highlight.withValues(alpha: .18)
            ..strokeWidth = .7,
        );
      }
    }

    // A soft raking light spans the back boards, leaving the books in relief.
    canvas.drawRect(
      back,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            palette.highlight.withValues(alpha: .38),
            palette.highlight.withValues(alpha: .025),
            palette.edge.withValues(alpha: .13),
          ],
          stops: const [0, .57, 1],
        ).createShader(back),
    );

    // Side faces and their inner bevels give the back a physical recess.
    for (final left in [true, false]) {
      final face = Rect.fromLTWH(
        left ? 0 : size.width - side,
        0,
        side,
        size.height,
      );
      canvas.drawRect(face, Paint()..color = palette.front);
      _grain(
        canvas,
        face,
        palette,
        seed + (left ? 91 : 139),
        vertical: true,
        spacing: 3,
      );
      final bevel = Rect.fromLTWH(
        left ? side - 3 : size.width - side,
        inset,
        3,
        back.height,
      );
      canvas.drawRect(
        bevel,
        Paint()..color = left ? palette.edge : palette.top,
      );
      final shadowWidth = math.min(22.0, back.width / 4);
      final shadow = Rect.fromLTWH(
        left ? back.left : back.right - shadowWidth,
        back.top,
        shadowWidth,
        back.height,
      );
      _wash(
        canvas,
        shadow,
        palette.shadow.withValues(alpha: left ? .25 : .36),
        left ? Alignment.centerLeft : Alignment.centerRight,
        left ? Alignment.centerRight : Alignment.centerLeft,
      );
    }
    final lintel = Rect.fromLTWH(
      side,
      0,
      math.max(0, size.width - side * 2),
      inset,
    );
    canvas.drawRect(lintel, Paint()..color = palette.front);
    _grain(canvas, lintel, palette, seed + 51, vertical: false, spacing: 2.5);
    _wash(
      canvas,
      Rect.fromLTWH(back.left, back.top, back.width, math.min(30, back.height)),
      palette.shadow.withValues(alpha: .28),
      Alignment.topCenter,
      Alignment.bottomCenter,
    );
    canvas.drawLine(
      Offset(side, inset),
      Offset(size.width - side, inset),
      Paint()
        ..color = palette.edge.withValues(alpha: .65)
        ..strokeWidth = 1,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(outer.deflate(.5), const Radius.circular(6)),
      Paint()
        ..color = palette.edge.withValues(alpha: .5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CabinetPainter oldDelegate) =>
      oldDelegate.palette != palette ||
      oldDelegate.seed != seed ||
      oldDelegate.opacity != opacity ||
      oldDelegate.sideWidth != sideWidth ||
      oldDelegate.topInset != topInset;
}

class _PlankPainter extends CustomPainter {
  const _PlankPainter(this.palette, this.seed, this.opacity);
  final ShelfWoodPalette palette;
  final int seed;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || opacity <= 0) return;
    if (opacity < 1) {
      canvas.saveLayer(
        Offset.zero & size,
        Paint()..color = Colors.white.withValues(alpha: opacity),
      );
    }
    _paintPlank(canvas, size);
    if (opacity < 1) canvas.restore();
  }

  void _paintPlank(Canvas canvas, Size size) {
    final area = Offset.zero & size;
    final lip = math.min(7.0, size.height * .26);
    final front = Rect.fromLTRB(0, lip, size.width, size.height);
    canvas.drawRect(area, Paint()..color = palette.front);
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, lip),
      Paint()..color = palette.top,
    );
    _grain(canvas, front, palette, seed + 203, vertical: false, spacing: 2.3);
    _grain(
      canvas,
      Rect.fromLTWH(0, 0, size.width, lip),
      palette,
      seed + 271,
      vertical: false,
      spacing: 2,
    );
    canvas.drawRect(
      Rect.fromLTWH(0, lip, size.width, 1.2),
      Paint()..color = palette.highlight.withValues(alpha: .5),
    );
    canvas.drawRect(
      Rect.fromLTWH(0, lip + 1.2, size.width, 1),
      Paint()..color = palette.edge.withValues(alpha: .28),
    );
    _wash(
      canvas,
      front,
      palette.edge.withValues(alpha: .16),
      Alignment.bottomCenter,
      Alignment.topCenter,
    );
    canvas.drawRect(
      Rect.fromLTWH(0, size.height - 2, size.width, 2),
      Paint()..color = palette.edge,
    );
    canvas.drawLine(
      const Offset(0, .5),
      Offset(size.width, .5),
      Paint()
        ..color = palette.highlight.withValues(alpha: .42)
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(_PlankPainter oldDelegate) =>
      oldDelegate.palette != palette ||
      oldDelegate.seed != seed ||
      oldDelegate.opacity != opacity;
}

/// Background painter for a spine. Fills the base before painting restrained
/// cloth weave (or paper fibers) and binding creases. Keep text/images above it.
class BookClothPainter extends CustomPainter {
  const BookClothPainter({
    required this.color,
    this.horizontal = false,
    this.seed = 0,
    this.paper = false,
  });

  final Color color;
  final bool horizontal, paper;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.save();
    if (horizontal) {
      canvas.translate(size.width, 0);
      canvas.rotate(math.pi / 2);
      size = Size(size.height, size.width);
    }
    final rect = Offset.zero & size;
    canvas.clipRRect(RRect.fromRectAndRadius(rect, const Radius.circular(3)));
    canvas.drawRect(rect, Paint()..color = color);
    final fiber = Path(), weave = Path();
    final count = (size.height / (paper ? 5 : 3)).ceil().clamp(1, 96);
    for (var i = 0; i < count; i++) {
      final y = (i + _noise(i, seed) * .6) * size.height / count;
      fiber.moveTo(0, y);
      fiber.lineTo(size.width, y + (_noise(i + 40, seed) - .5) * .7);
    }
    if (!paper) {
      final across = (size.width / 3).ceil().clamp(1, 28);
      for (var i = 0; i < across; i++) {
        final x = (i + .3 + _noise(i + 13, seed) * .5) * size.width / across;
        weave.moveTo(x, 0);
        weave.lineTo(x + .2, size.height);
      }
    }
    canvas.drawPath(
      fiber,
      Paint()
        ..color = Colors.white.withValues(alpha: paper ? .045 : .055)
        ..style = PaintingStyle.stroke
        ..strokeWidth = .55,
    );
    canvas.drawPath(
      weave,
      Paint()
        ..color = Colors.black.withValues(alpha: .045)
        ..style = PaintingStyle.stroke
        ..strokeWidth = .6,
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          colors: [
            Colors.black.withValues(alpha: .13),
            Colors.white.withValues(alpha: .13),
            Colors.transparent,
            Colors.transparent,
            Colors.black.withValues(alpha: .22),
          ],
          stops: const [0, .08, .19, .76, 1],
        ).createShader(rect),
    );
    canvas.drawLine(
      const Offset(3, 0),
      Offset(3, size.height),
      Paint()
        ..color = Colors.black.withValues(alpha: .13)
        ..strokeWidth = .7,
    );
    canvas.drawLine(
      const Offset(4, 0),
      Offset(4, size.height),
      Paint()
        ..color = Colors.white.withValues(alpha: .14)
        ..strokeWidth = .7,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(BookClothPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.horizontal != horizontal ||
      oldDelegate.seed != seed ||
      oldDelegate.paper != paper;
}

double _noise(int index, int seed) {
  var value = (index * 1103515245 + seed * 12345 + 1013904223) & 0x7fffffff;
  value ^= value >> 13;
  value = (value * 1274126177) & 0x7fffffff;
  return value / 0x7fffffff;
}

void _wash(
  Canvas canvas,
  Rect rect,
  Color color,
  Alignment begin,
  Alignment end,
) {
  if (rect.isEmpty) return;
  canvas.drawRect(
    rect,
    Paint()
      ..shader = LinearGradient(
        begin: begin,
        end: end,
        colors: [color, color.withValues(alpha: 0)],
      ).createShader(rect),
  );
}

void _grain(
  Canvas canvas,
  Rect rect,
  ShelfWoodPalette palette,
  int seed, {
  required bool vertical,
  required double spacing,
}) {
  if (rect.isEmpty) return;
  final cross = vertical ? rect.width : rect.height;
  final length = vertical ? rect.height : rect.width;
  final count = (cross / spacing).ceil().clamp(2, 72);
  final dark = Path(), light = Path();
  Offset point(double across, double along) => vertical
      ? Offset(rect.left + across, rect.top + along)
      : Offset(rect.left + along, rect.top + across);
  for (var i = 0; i < count; i++) {
    final across = (i + .15 + _noise(i, seed) * .75) * cross / count;
    final amplitude = math.min(3.0, cross * .035) * (.4 + _noise(i + 17, seed));
    final start = length * _noise(i + 71, seed) * .18;
    final end = length * (.78 + _noise(i + 103, seed) * .22);
    final a = point(across, start);
    final b = point(across - amplitude, length * .34);
    final c = point(across + amplitude * 1.4, length * .67);
    final d = point(across - amplitude * .3, end);
    final path = i % 3 == 0 ? light : dark;
    path.moveTo(a.dx, a.dy);
    path.cubicTo(b.dx, b.dy, c.dx, c.dy, d.dx, d.dy);
  }
  canvas.save();
  canvas.clipRect(rect);
  canvas.drawPath(
    dark,
    Paint()
      ..color = palette.grain.withValues(alpha: .095)
      ..style = PaintingStyle.stroke
      ..strokeWidth = .65,
  );
  canvas.drawPath(
    light,
    Paint()
      ..color = palette.highlight.withValues(alpha: .16)
      ..style = PaintingStyle.stroke
      ..strokeWidth = .7,
  );
  canvas.restore();
}
