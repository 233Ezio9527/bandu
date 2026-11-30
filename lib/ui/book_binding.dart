import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'shelf_materials.dart';
import 'window_appearance.dart';

// Cloth and lettering travel together from shelf spine to front cover.
enum BookBinding {
  spruce(Color(0xff4b5d46), Color(0xfff6edd9)),
  linen(Color(0xffc4ac7f), Color(0xff392f23)),
  oxblood(Color(0xff7c4439), Color(0xffffebce)),
  vellum(Color(0xffd7d0b9), Color(0xff354037)),
  slate(Color(0xff314656), Color(0xffeee0c5)),
  sage(Color(0xffb2b7ac), Color(0xff263932)),
  umber(Color(0xff745b42), Color(0xfffaf0d7)),
  marine(Color(0xff466569), Color(0xfff4ead7));

  const BookBinding(this.cloth, this.ink);
  final Color cloth, ink;
  static BookBinding forId(int id) => values[id % values.length];
}

class BoundBookCover extends StatelessWidget {
  const BoundBookCover({
    super.key,
    required this.id,
    required this.title,
    required this.author,
    this.artwork,
  });

  final int id;
  final String title, author;
  final Widget? artwork;

  @override
  Widget build(BuildContext context) {
    final binding = BookBinding.forId(id);
    final ink = WindowAppearance.of(context).foreground(binding.ink);
    return ExcludeSemantics(
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(3),
          boxShadow: const [
            BoxShadow(
              color: Color(0x280f1d18),
              offset: Offset(2, 3),
              blurRadius: 5,
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: const BorderRadius.horizontal(
            left: Radius.circular(2),
            right: Radius.circular(4),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (artwork == null) ...[
                RepaintBoundary(
                  child: CustomPaint(
                    painter: BookClothPainter(color: binding.cloth, seed: id),
                    foregroundPainter: _CoverStamp(binding, id),
                  ),
                ),
                LayoutBuilder(
                  builder: (context, bounds) {
                    final w = bounds.maxWidth;
                    final small = w < 95 || bounds.maxHeight < 105;
                    return Padding(
                      padding: EdgeInsets.fromLTRB(
                        w * .15,
                        bounds.maxHeight * .12,
                        w * .1,
                        bounds.maxHeight * .18,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              maxLines: small ? 3 : 4,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'SimSun',
                                fontFamilyFallback: const [
                                  'Noto Serif CJK SC',
                                  'serif',
                                ],
                                fontSize: (w * .15).clamp(9, 29),
                                fontWeight: FontWeight.w600,
                                color: ink,
                                height: 1.32,
                                letterSpacing: small ? 0 : 1,
                              ),
                            ),
                          ),
                          if (author.trim().isNotEmpty && !small)
                            Text(
                              author,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: ink,
                                fontSize: (w * .065).clamp(10, 14),
                                letterSpacing: .8,
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ] else
                artwork!,
              IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      stops: const [0, .026, .045, .061, .076, .96, 1],
                      colors: const [
                        Color(0x18000000),
                        Color(0x1effffff),
                        Color(0x22000000),
                        Color(0x0fffffff),
                        Colors.transparent,
                        Colors.transparent,
                        Color(0x1b000000),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// Fine foil linework stays below the title and byline.
class _CoverStamp extends CustomPainter {
  const _CoverStamp(this.binding, this.seed);
  final BookBinding binding;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width, h = size.height;
    final pen = Paint()
      ..color = binding.ink.withValues(alpha: .51)
      ..strokeWidth = (w * .005).clamp(.5, 1.2)
      ..style = PaintingStyle.stroke;
    canvas.drawLine(Offset(w * .15, h * .085), Offset(w * .38, h * .085), pen);
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, h * .85, w, h * .15));
    switch (seed % 3) {
      case 0:
        for (var i = 0; i < 8; i++) {
          canvas.drawArc(
            Rect.fromCircle(
              center: Offset(w * .64, h * 1.15),
              radius: h * (.19 + i * .018),
            ),
            math.pi,
            math.pi,
            false,
            pen,
          );
        }
      case 1:
        for (var i = 0; i < 7; i++) {
          final y = h * (.85 + i * .021);
          final curve = Path()
            ..moveTo(0, y)
            ..quadraticBezierTo(w * .32, y + h * .065, w * .58, y)
            ..quadraticBezierTo(w * .83, y - h * .055, w, y);
          canvas.drawPath(curve, pen);
        }
      default:
        for (var i = -2; i < 10; i++) {
          final x = w * i / 7;
          canvas.drawLine(Offset(x, h), Offset(x + w * .24, h * .85), pen);
        }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CoverStamp old) =>
      binding != old.binding || seed != old.seed;
}
