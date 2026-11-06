import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart' show BuildContext;
import 'package:path/path.dart' as p;

import '../data/shelf_repository.dart';
import 'cover_crop_dialog.dart';

Future<void> chooseBookCover(
  ShelfRepository repository,
  int bookId, {
  BuildContext? context,
  bool Function()? canMutate,
}) async {
  void check() {
    if (canMutate?.call() == false) {
      throw const FormatException('书库状态已变化，封面未保存');
    }
  }

  check();
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
    withData: false,
    withReadStream: true,
  );
  if (result == null) return;
  check();
  final selected = result.files.single;
  if (selected.size > 12 * 1024 * 1024) {
    throw const FormatException('封面文件最多12 MiB，请先缩小图片');
  }
  final stream =
      selected.readStream ??
      (selected.path == null ? null : File(selected.path!).openRead());
  if (stream == null) throw const FormatException('无法读取封面');
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    check();
    if (bytes.length + chunk.length > 12 * 1024 * 1024) {
      throw const FormatException('封面文件最多12 MiB');
    }
    bytes.add(chunk);
  }
  final source = bytes.takeBytes();
  ui.Rect? crop;
  if (context != null) {
    final preview = await decodeCoverPreview(source);
    try {
      if (!context.mounted) return;
      check();
      crop = await showCoverCropDialog(context, preview);
      if (crop == null) return;
    } finally {
      preview.dispose();
    }
  }
  check();
  await saveBookCover(
    repository,
    bookId,
    source,
    crop: crop,
    canMutate: canMutate,
  );
}

Future<ui.Image> decodeCoverPreview(Uint8List bytes) async {
  if (bytes.isEmpty || bytes.length > 12 * 1024 * 1024) {
    throw const FormatException('封面文件为空或超过12 MiB');
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width * descriptor.height > 40000000) {
      throw const FormatException('封面超过4000万像素，请先缩小图片');
    }
    final scale = math.min(
      1.0,
      1024 / math.max(descriptor.width, descriptor.height),
    );
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    return (await codec.getNextFrame()).image;
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}

Future<void> saveBookCover(
  ShelfRepository repository,
  int bookId,
  Uint8List bytes, {
  ui.Rect? crop,
  bool Function()? canMutate,
}) async {
  void check() {
    if (canMutate?.call() == false) {
      throw const FormatException('书库状态已变化，封面未保存');
    }
  }

  check();
  if (bytes.isEmpty || bytes.length > 12 * 1024 * 1024) {
    throw const FormatException('封面文件为空或超过12 MiB');
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  ui.Image? cropped;
  ui.Picture? picture;
  File? file;
  var committed = false;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width * descriptor.height > 40000000) {
      throw const FormatException('封面超过4000万像素，请先缩小图片');
    }
    if (crop != null &&
        (!crop.isFinite ||
            crop.isEmpty ||
            crop.left < 0 ||
            crop.top < 0 ||
            crop.right > 1 ||
            crop.bottom > 1)) {
      throw const FormatException('封面裁剪范围无效');
    }
    final scale = math.min(
      1.0,
      crop == null
          ? math.min(320 / descriptor.width, 480 / descriptor.height)
          : 1600 / math.max(descriptor.width, descriptor.height),
    );
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    image = (await codec.getNextFrame()).image;
    check();
    if (crop != null) {
      final recorder = ui.PictureRecorder();
      // The output canvas uses the same normalized decoded coordinates as the preview.
      final output = ui.Canvas(recorder);
      output.drawImageRect(
        image,
        ui.Rect.fromLTWH(
          crop.left * image.width,
          crop.top * image.height,
          crop.width * image.width,
          crop.height * image.height,
        ),
        const ui.Rect.fromLTWH(0, 0, 320, 480),
        ui.Paint()..filterQuality = ui.FilterQuality.high,
      );
      picture = recorder.endRecording();
      cropped = await picture.toImage(320, 480);
    }
    final encoded = await (cropped ?? image).toByteData(
      format: ui.ImageByteFormat.png,
    );
    if (encoded == null) throw const FormatException('封面编码失败');
    final name = '$bookId-${DateTime.now().microsecondsSinceEpoch}.png';
    file = File(p.join(repository.root.path, 'covers', name));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(
      encoded.buffer.asUint8List(encoded.offsetInBytes, encoded.lengthInBytes),
      flush: true,
    );
    check();
    await repository.cover(bookId, name, canCommit: canMutate);
    committed = true;
    await repository.cleanup();
  } finally {
    image?.dispose();
    cropped?.dispose();
    picture?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
    if (!committed && file != null && await file.exists()) await file.delete();
  }
}
