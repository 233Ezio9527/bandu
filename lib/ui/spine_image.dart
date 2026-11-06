import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart' show BuildContext;

import '../data/shelf_layout.dart';
import 'cover_crop_dialog.dart';
import 'cover_image.dart';

/// A separately managed spine image never overwrites the front cover.
Future<String?> chooseSpineImage(
  ShelfLayoutRepository layouts, {
  required BuildContext context,
  required bool Function() canMutate,
}) async {
  void check() {
    if (!context.mounted || !canMutate()) {
      throw const FormatException('书库状态已变化，书脊未保存');
    }
  }

  check();
  final picked = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
    withData: false,
    withReadStream: true,
  );
  if (picked == null) return null;
  check();
  final file = picked.files.single;
  if (file.size > 12 * 1024 * 1024) {
    throw const FormatException('书脊图片最多12 MiB');
  }
  final stream =
      file.readStream ??
      (file.path == null ? null : File(file.path!).openRead());
  if (stream == null) throw const FormatException('无法读取书脊图片');
  final builder = BytesBuilder(copy: false);
  await for (final bytes in stream) {
    check();
    if (builder.length + bytes.length > 12 * 1024 * 1024) {
      throw const FormatException('书脊图片最多12 MiB');
    }
    builder.add(bytes);
  }
  final image = await decodeCoverPreview(builder.takeBytes());
  ui.Picture? picture;
  ui.Image? resized;
  try {
    check();
    // Use the same bounded decoded image for the preview and final crop so the
    // normalized selection maps exactly to the saved pixels.
    if (!context.mounted) return null;
    final crop = await showCoverCropDialog(
      context,
      image,
      aspectRatio: 1 / 4,
      aspectRatioLabel: '1:4',
      imageLabel: '书脊',
    );
    if (crop == null) return null;
    check();
    if (!crop.isFinite ||
        crop.isEmpty ||
        crop.left < 0 ||
        crop.top < 0 ||
        crop.right > 1 ||
        crop.bottom > 1) {
      throw const FormatException('书脊裁剪范围无效');
    }
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      image,
      ui.Rect.fromLTWH(
        crop.left * image.width,
        crop.top * image.height,
        crop.width * image.width,
        crop.height * image.height,
      ),
      const ui.Rect.fromLTWH(0, 0, 160, 640),
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );
    picture = recorder.endRecording();
    resized = await picture.toImage(160, 640);
    final png = await resized.toByteData(format: ui.ImageByteFormat.png);
    if (png == null) throw const FormatException('书脊图片编码失败');
    check();
    return await layouts.saveSpine(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      canCommit: () => context.mounted && canMutate(),
    );
  } finally {
    resized?.dispose();
    picture?.dispose();
    image.dispose();
  }
}
