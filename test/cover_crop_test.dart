import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/cover_crop_dialog.dart';
import 'package:bandu_reader/ui/cover_image.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/picker_stub.dart';
import 'helpers/real_ui_wait.dart';

Future<Uint8List> _source({int width = 800, int height = 600}) async {
  final recorder = ui.PictureRecorder();
  final painter = ui.Canvas(recorder);
  painter.drawRect(
    ui.Rect.fromLTWH(0, 0, width / 2, height.toDouble()),
    ui.Paint()..color = const ui.Color(0xffff0000),
  );
  painter.drawRect(
    ui.Rect.fromLTWH(width / 2, 0, width / 2, height.toDouble()),
    ui.Paint()..color = const ui.Color(0xff0000ff),
  );
  final picture = recorder.endRecording(),
      image = await picture.toImage(width, height);
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
        .asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('source-normalized crop saves the selected pixels at2:3 without mutating the source', () async {
    final root = await Directory.systemTemp.createTemp('bandu058-crop-data-'),
        store = ReaderStore.forTest(NativeDatabase.memory());
    final shelf = ShelfRepository(store, root),
        id = await store.addBook('封面测试', 'original.txt');
    final bytes = await _source(width: 1000, height: 1000),
        before = '${sha256.convert(bytes)}';
    try {
      await saveBookCover(
        shelf,
        id,
        bytes,
        crop: const ui.Rect.fromLTWH(0, 0, 1 / 3, .5),
      );
      final cover = (await shelf.byId(id))!.cover,
          file = File(p.join(root.path, 'covers', cover));
      final codec = await ui.instantiateImageCodec(await file.readAsBytes()),
          image = (await codec.getNextFrame()).image;
      try {
        expect(image.width, 320);
        expect(image.height, 480);
        final pixels = (await image.toByteData())!;
        final center = (240 * 320 + 160) * 4;
        expect(pixels.getUint8(center), 255);
        expect(pixels.getUint8(center + 1), 0);
        expect(pixels.getUint8(center + 2), 0);
        expect(pixels.getUint8(center + 3), 255);
      } finally {
        image.dispose();
        codec.dispose();
      }
      expect('${sha256.convert(bytes)}', before);
      expect((await shelf.byId(id))!.book.path, 'original.txt');
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });

  test('limits, malformed crop and a revoked commit leave the prior cover and no orphan output', () async {
    final root = await Directory.systemTemp.createTemp('bandu058-crop-guard-'),
        store = ReaderStore.forTest(NativeDatabase.memory());
    final shelf = ShelfRepository(store, root),
        id = await store.addBook('封面测试', 'original.txt'),
        bytes = await _source();
    try {
      await saveBookCover(shelf, id, bytes);
      final old = (await shelf.byId(id))!.cover;
      await expectLater(
        decodeCoverPreview(Uint8List(12 * 1024 * 1024 + 1)),
        throwsFormatException,
      );
      await expectLater(
        saveBookCover(
          shelf,
          id,
          bytes,
          crop: const ui.Rect.fromLTWH(-.1, 0, .5, .5),
        ),
        throwsFormatException,
      );
      var checks = 0;
      await expectLater(
        saveBookCover(shelf, id, bytes, canMutate: () => checks++ < 2),
        throwsFormatException,
      );
      expect((await shelf.byId(id))!.cover, old);
      expect(
        Directory(p.join(root.path, 'covers'))
            .listSync()
            .whereType<File>()
            .map((f) => p.basename(f.path)),
        [old],
      );
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });

  for (final size in [const Size(393, 852), const Size(852, 393)]) {
    testWidgets(
      'crop preview zoom and dragging use image coordinates at$size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final bytes = await tester.runAsync(_source),
            image = await tester.runAsync(() => decodeCoverPreview(bytes!));
        Rect? crop;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    crop = await showCoverCropDialog(context, image!);
                  },
                  child: const Text('裁剪'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('裁剪'));
        await tester.pumpAndSettle();
        final slider = find.byKey(const ValueKey('cover-crop-zoom'));
        await tester.ensureVisible(slider);
        await tester.tap(slider);
        await tester.pumpAndSettle();
        final canvas = find.byKey(const ValueKey('cover-crop-canvas'));
        await tester.ensureVisible(canvas);
        await tester.pumpAndSettle();
        expect(canvas.hitTestable(), findsOneWidget);
        await tester.dragFrom(tester.getCenter(canvas), const Offset(70, 0));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('cover-crop-confirm')),
        );
        await tester.tap(find.byKey(const ValueKey('cover-crop-confirm')));
        await tester.pumpAndSettle();
        expect(crop, isNotNull);
        expect(crop!.width, lessThan(.5));
        expect(crop!.center.dx, greaterThan(.5));
        expect(
          (crop!.width * image!.width) / (crop!.height * image.height),
          closeTo(2 / 3, .000001),
        );
        expect(crop!.left, greaterThanOrEqualTo(0));
        expect(crop!.right, lessThanOrEqualTo(1));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        image.dispose();
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }

  testWidgets(
    'dragging a corner resizes the fixed-aspect frame instead of the letterbox',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final bytes = await tester.runAsync(_source),
          image = await tester.runAsync(() => decodeCoverPreview(bytes!));
      Rect? crop;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  crop = await showCoverCropDialog(context, image!);
                },
                child: const Text('裁剪'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('裁剪'));
      await tester.pumpAndSettle();
      final bounds = tester.getRect(
        find.byKey(const ValueKey('cover-crop-canvas')),
      );
      final fitted = applyBoxFit(
        BoxFit.contain,
        Size(image!.width.toDouble(), image.height.toDouble()),
        bounds.size,
      );
      final area = Alignment.center.inscribe(fitted.destination, bounds);
      await tester.dragFrom(
        Offset(area.left + area.width * .25 + 1, area.top + 1),
        const Offset(25, 30),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cover-crop-confirm')));
      await tester.pumpAndSettle();
      expect(crop!.width, lessThan(.5));
      expect(
        (crop!.width * image.width) / (crop!.height * image.height),
        closeTo(2 / 3, .000001),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      image.dispose();
    },
  );

  testWidgets(
    'an actual picked cover cancels without writes and explicit confirmation saves the cropped cover',
    (tester) async {
      final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bandu058-crop-cancel-'),
          ))!,
          store = ReaderStore.forTest(NativeDatabase.memory());
      final shelf = ShelfRepository(store, root),
          id = await store.addBook('封面测试', 'original.txt');
      final bytes = await tester.runAsync(_source);
      FilePicker.platform = FixturePicker([
        PlatformFile(
          name: 'synthetic.png',
          size: bytes!.length,
          readStream: Stream.value(bytes),
        ),
      ]);
      var done = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  await chooseBookCover(
                    shelf,
                    id,
                    context: context,
                    canMutate: () => true,
                  );
                  done = true;
                },
                child: const Text('选择封面'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('选择封面'));
      await waitForRealUi(
        tester,
        () => find.byType(CoverCropDialog).evaluate().isNotEmpty,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await waitForRealUi(tester, () => done);
      expect((await shelf.byId(id))!.cover, '');
      expect(
        await tester.runAsync(
          () => Directory(p.join(root.path, 'covers')).exists(),
        ),
        false,
      );
      FilePicker.platform = FixturePicker([
        PlatformFile(
          name: 'synthetic.png',
          size: bytes.length,
          readStream: Stream.value(bytes),
        ),
      ]);
      done = false;
      await tester.tap(find.text('选择封面'));
      await waitForRealUi(
        tester,
        () => find.byType(CoverCropDialog).evaluate().isNotEmpty,
      );
      await tester.tap(find.byKey(const ValueKey('cover-crop-confirm')));
      await waitForRealUi(tester, () => done);
      final saved = (await shelf.byId(id))!.cover;
      expect(saved, isNotEmpty);
      final encoded = await tester.runAsync(
        () => File(p.join(root.path, 'covers', saved)).readAsBytes(),
      );
      final buffer = await ui.ImmutableBuffer.fromUint8List(encoded!),
          descriptor = await ui.ImageDescriptor.encoded(buffer);
      expect(descriptor.width, 320);
      expect(descriptor.height, 480);
      descriptor.dispose();
      buffer.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await store.close();
        await root.delete(recursive: true);
      });
    },
  );
}
