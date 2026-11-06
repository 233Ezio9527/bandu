import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;

/// Crop coordinates are normalized against the decoded source, never the
/// letterboxed preview. Front covers default to 2:3; spines use 1:4.
Future<Rect?> showCoverCropDialog(
  BuildContext context,
  ui.Image image, {
  double aspectRatio = 2 / 3,
  String aspectRatioLabel = '2:3',
  String imageLabel = '封面',
}) => showDialog<Rect>(
  context: context,
  barrierDismissible: false,
  builder: (_) => CoverCropDialog(
    image: image,
    aspectRatio: aspectRatio,
    aspectRatioLabel: aspectRatioLabel,
    imageLabel: imageLabel,
  ),
);

class CoverCropDialog extends StatefulWidget {
  const CoverCropDialog({
    super.key,
    required this.image,
    this.aspectRatio = 2 / 3,
    this.aspectRatioLabel = '2:3',
    this.imageLabel = '封面',
  }) : assert(aspectRatio > 0 && aspectRatio < double.infinity);
  final ui.Image image;
  final double aspectRatio;
  final String aspectRatioLabel, imageLabel;
  @override
  State<CoverCropDialog> createState() => _CoverCropDialogState();
}

class _CoverCropDialogState extends State<CoverCropDialog> {
  late final double _ratio =
      widget.aspectRatio * widget.image.height / widget.image.width;
  late final Rect _base = _ratio >= 1
      ? Rect.fromLTWH(0, (1 - 1 / _ratio) / 2, 1, 1 / _ratio)
      : Rect.fromLTWH((1 - _ratio) / 2, 0, _ratio, 1);
  late Rect _crop = _base;
  double _zoom = 1;
  int _handle = -1;
  Rect _imageRect = Rect.zero;
  Offset? _anchor;
  Offset? _down;

  Rect _displayCrop() => Rect.fromLTWH(
    _imageRect.left + _crop.left * _imageRect.width,
    _imageRect.top + _crop.top * _imageRect.height,
    _crop.width * _imageRect.width,
    _crop.height * _imageRect.height,
  );
  Offset _normalized(Offset point) => Offset(
    ((point.dx - _imageRect.left) / _imageRect.width).clamp(0, 1),
    ((point.dy - _imageRect.top) / _imageRect.height).clamp(0, 1),
  );
  void _start(DragStartDetails details) {
    final crop = _displayCrop();
    final corners = [
      crop.topLeft,
      crop.topRight,
      crop.bottomRight,
      crop.bottomLeft,
    ];
    _handle = -1;
    final point = _down ?? details.localPosition;
    var distance = math.min(24.0, math.min(crop.width, crop.height) / 3);
    for (var i = 0; i < corners.length; i++) {
      final next = (corners[i] - point).distance;
      if (next < distance) {
        distance = next;
        _handle = i;
      }
    }
    if (_handle >= 0) {
      _anchor = [
        _crop.bottomRight,
        _crop.bottomLeft,
        _crop.topLeft,
        _crop.topRight,
      ][_handle];
    } else if (crop.contains(point)) {
      _handle = 4;
    }
  }

  void _drag(DragUpdateDetails details) {
    if (_imageRect.isEmpty || _handle < 0) return;
    setState(() {
      if (_handle == 4) {
        _crop = Rect.fromLTWH(
          (_crop.left + details.delta.dx / _imageRect.width).clamp(
            0,
            1 - _crop.width,
          ),
          (_crop.top + details.delta.dy / _imageRect.height).clamp(
            0,
            1 - _crop.height,
          ),
          _crop.width,
          _crop.height,
        );
      } else {
        final anchor = _anchor!, point = _normalized(details.localPosition);
        final left = _handle == 0 || _handle == 3, top = _handle < 2;
        final maximum = math.min(
          left ? anchor.dx : 1 - anchor.dx,
          (top ? anchor.dy : 1 - anchor.dy) * _ratio,
        );
        final minimum = math.min(maximum, _base.width / 4);
        final width = math
            .max(
              (point.dx - anchor.dx).abs(),
              (point.dy - anchor.dy).abs() * _ratio,
            )
            .clamp(minimum, maximum);
        final height = width / _ratio;
        _crop = Rect.fromLTWH(
          left ? anchor.dx - width : anchor.dx,
          top ? anchor.dy - height : anchor.dy,
          width,
          height,
        );
        _zoom = (_base.width / width).clamp(1, 4);
      }
    });
  }

  void _setZoom(double zoom) {
    final center = _crop.center;
    final width = _base.width / zoom, height = _base.height / zoom;
    setState(() {
      _zoom = zoom;
      _crop = Rect.fromLTWH(
        (center.dx - width / 2).clamp(0, 1 - width),
        (center.dy - height / 2).clamp(0, 1 - height),
        width,
        height,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final height = (MediaQuery.sizeOf(context).height * .43).clamp(
      130.0,
      340.0,
    );
    return AlertDialog(
      title: Text('裁剪${widget.imageLabel}'),
      scrollable: true,
      content: SizedBox(
        width: 600,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '拖动选框移动；拖动四角调整范围，保存为 ${widget.aspectRatioLabel} ${widget.imageLabel}。',
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: height,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final source = Size(
                    widget.image.width.toDouble(),
                    widget.image.height.toDouble(),
                  );
                  final fitted = applyBoxFit(
                    BoxFit.contain,
                    source,
                    constraints.biggest,
                  );
                  _imageRect = Alignment.center.inscribe(
                    fitted.destination,
                    Offset.zero & constraints.biggest,
                  );
                  return Semantics(
                    label: '${widget.imageLabel}裁剪区域，拖动选框或四角调整',
                    child: GestureDetector(
                      key: const ValueKey('cover-crop-canvas'),
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onPanDown: (details) => _down = details.localPosition,
                      onPanStart: _start,
                      onPanUpdate: _drag,
                      onPanCancel: () {
                        _down = null;
                        _handle = -1;
                      },
                      onPanEnd: (_) {
                        _down = null;
                        _handle = -1;
                      },
                      child: CustomPaint(
                        painter: _CropPainter(
                          widget.image,
                          _imageRect,
                          _displayCrop(),
                        ),
                        size: constraints.biggest,
                      ),
                    ),
                  );
                },
              ),
            ),
            Row(
              children: [
                const Text('放大裁剪'),
                Expanded(
                  child: Slider(
                    key: const ValueKey('cover-crop-zoom'),
                    value: _zoom,
                    min: 1,
                    max: 4,
                    label: '${_zoom.toStringAsFixed(1)} 倍',
                    onChanged: _setZoom,
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _crop = _base;
                    _zoom = 1;
                  }),
                  child: const Text('居中重置'),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('cover-crop-confirm'),
          onPressed: () => Navigator.pop(context, _crop),
          child: Text('使用裁剪${widget.imageLabel}'),
        ),
      ],
    );
  }
}

class _CropPainter extends CustomPainter {
  _CropPainter(this.image, this.imageRect, this.crop);
  final ui.Image image;
  final Rect imageRect, crop;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = const Color(0xff222725),
    );
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      imageRect,
      Paint()..filterQuality = FilterQuality.medium,
    );
    final shade = Path.combine(
      PathOperation.difference,
      Path()..addRect(imageRect),
      Path()..addRect(crop),
    );
    canvas.drawPath(shade, Paint()..color = const Color(0x99000000));
    canvas.drawRect(
      crop,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = Colors.white,
    );
    final guide = Paint()
      ..color = const Color(0x88ffffff)
      ..strokeWidth = 1;
    for (var i = 1; i <= 2; i++) {
      canvas.drawLine(
        Offset(crop.left + crop.width * i / 3, crop.top),
        Offset(crop.left + crop.width * i / 3, crop.bottom),
        guide,
      );
      canvas.drawLine(
        Offset(crop.left, crop.top + crop.height * i / 3),
        Offset(crop.right, crop.top + crop.height * i / 3),
        guide,
      );
    }
    for (final point in [
      crop.topLeft,
      crop.topRight,
      crop.bottomRight,
      crop.bottomLeft,
    ]) {
      canvas.drawCircle(point, 8, Paint()..color = Colors.white);
      canvas.drawCircle(
        point,
        8,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0xff376756),
      );
    }
  }

  @override
  bool shouldRepaint(_CropPainter oldDelegate) =>
      oldDelegate.crop != crop ||
      oldDelegate.imageRect != imageRect ||
      oldDelegate.image != image;
}
