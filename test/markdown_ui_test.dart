import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:bandu_reader/core/markdown_resources.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/markdown_image.dart';
import 'package:bandu_reader/ui/reader_surface.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/picker_stub.dart';
import 'helpers/real_ui_wait.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAACAAAAAwCAIAAAD/zu84AAAASElEQVR4nO3RMRHAMAwEQTs8wik0zJ9AIJwbdbsAXjOn/Z5vTXpG15cDF/wgSZQkShIliZJESaIkUZIoSZQkShIliZJEaTzRD65/ATY2pIr+AAAAAElFTkSuQmCC',
);

class _Assets implements MarkdownAssetAccess {
  Uint8List? bytes;
  int replacements = 0;
  @override
  Future<MarkdownAsset> load(String target) async => MarkdownAsset(
    target,
    bytes: bytes,
    notice: bytes == null ? '图片未收录，请选择本地图片' : '',
  );
  @override
  Future<void> replace(
    String target,
    String filename,
    Stream<List<int>> source, {
    bool Function()? cancelled,
  }) async {
    final result = await readMarkdownAssetStream(
      target,
      filename,
      source,
      cancelled: cancelled,
    );
    if (result.bytes == null) {
      throw FormatException(result.notice);
    }
    bytes = result.bytes;
    replacements++;
  }
}

void main() {
  setUp(() => FilePicker.platform = FixturePicker([]));
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'Markdown local replacement and image-cache release at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final oldPicker = FilePicker.platform, assets = _Assets();
          final picker = FixturePicker([
            PlatformFile(
              name: 'selected.png',
              size: _png.length,
              readStream: Stream.value(_png),
            ),
          ]);
          FilePicker.platform = picker;
          addTearDown(() => FilePicker.platform = oldPicker);
          const text = '# 河岸\n\n![插图](river.png)\n';
          final overlay = MarkdownPresentation().add(text, 0);
          final window = ReadingWindow(
            1,
            [const TextBlock(0, 0, text)],
            presentation: [
              ...overlay.runs,
              for (final i in overlay.images)
                EpubRun(i.start, i.end, const EpubStyle(), image: i.target),
            ],
            markupHidden: overlay.syntax,
            markdownResources: assets,
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Scaffold(
                body: ReaderSurface(
                  window: window,
                  fontSize: 20,
                  onSelection: (_) {},
                ),
              ),
            ),
          );
          await waitForRealUi(
            tester,
            () => find.text('选择本地图片').evaluate().isNotEmpty,
          );
          expect(find.byType(MarkdownImage), findsOneWidget);
          await tester.tap(find.text('选择本地图片'));
          await waitForRealUi(
            tester,
            () =>
                assets.replacements == 1 &&
                find.byTooltip('更换图片').evaluate().isNotEmpty,
          );
          expect(picker.withDataSeen, isFalse);
          expect(picker.readStreamSeen, isTrue);
          final image = tester.widget<Image>(find.byType(Image).first),
              key = await image.image.obtainKey(ImageConfiguration.empty);
          await waitForRealUi(
            tester,
            () => PaintingBinding.instance.imageCache.statusForKey(key).live,
            reason: 'Local PNG did not decode',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          expect(
            PaintingBinding.instance.imageCache.statusForKey(key).untracked,
            isTrue,
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
  for (final reverse in [false, true]) {
    testWidgets(
      'Markdown ${reverse ? 'reverse' : 'forward'} mouse selection retains canonical markup offsets and copies visible text',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(900, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        const text = '# 河岸\n\n银狐**等候**旅人。\n\n旅人*踌躇*片刻。\n';
        final overlay = MarkdownPresentation().add(text, 4096),
            key = GlobalKey<EpubSurfaceState>();
        final window = ReadingWindow(
          3,
          [const TextBlock(0, 4096, text)],
          presentation: overlay.runs,
          markupHidden: overlay.syntax,
        );
        SourceSelection? chosen;
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            if (call.method == 'Clipboard.hasStrings') {
              return {'value': copied != null};
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.windows),
            home: Scaffold(
              body: EpubSurface(
                key: key,
                window: window,
                fontSize: 20,
                onSelection: (s) => chosen = s,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final a = text.indexOf('银狐') + 1, b = text.lastIndexOf('旅人') + 2;
        final from = key.currentState!.pointForSource(4096 + a)!,
            to = key.currentState!.pointForSource(4096 + b)!;
        final gesture = await tester.startGesture(
          reverse ? to : from,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 30));
        await gesture.moveTo(reverse ? from : to);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(chosen, isNotNull);
        expect([chosen!.start, chosen!.end], [4096 + a, 4096 + b]);
        expect(chosen!.text, text.substring(a, b));
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          copied,
          removeHidden(chosen!.text, chosen!.start, overlay.syntax),
        );
        expect(copied, isNot(contains('**')));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
