import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/painted_source_marks.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'TXT 20M, Markdown and styled EPUB restore old marks without granting unread scope',
    (tester) async {
      const input = String.fromEnvironment('BANDU_FIXTURE');
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final source = Directory(File(input).parent.path);
      final manifest = jsonDecode(
        await File('${source.path}/manifest.json').readAsString(),
      ) as Map;
      expect(manifest['synthetic'], true);
      final scratch = await Directory(output)
          .createTemp('text-highlights-v022-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final capture = GlobalKey();
      final cases = <Map<String, Object?>>[];
      String? copiedAtPlatformBoundary;
      // The native host rejected OpenClipboard with Windows access error 5.
      // Keep the real mouse/keyboard/Actions path and inspect its exact platform
      // write payload, without depending on or logging another app's clipboard.
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedAtPlatformBoundary =
                (call.arguments as Map)['text'] as String;
          }
          if (call.method == 'Clipboard.getData') {
            return {'text': copiedAtPlatformBoundary};
          }
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': copiedAtPlatformBoundary != null};
          }
          return null;
        },
      );
      try {
        for (final name in ['novel.txt', 'report.md', 'novel.epub']) {
          copiedAtPlatformBoundary = null;
          final path = File('${scratch.path}/originals/$name');
          await path.parent.create(recursive: true);
          await File('${source.path}/$name').copy(path.path);
          final beforeHash = (await sha256.bind(path.openRead()).first)
              .toString();
          final id = await store.addBook('原生划线 $name', path.path);
          final imported = await IngestJob().run(
            path.path,
            (blocks) => store.addBlocks(id, blocks),
            (_) {},
            onChapters: (chapters) => store.addChapters(id, chapters),
            onPresentation: (runs) => store.addPresentation(id, runs),
          );
          if (name.endsWith('.epub')) await store.finishPresentation(id);
          await store.setState(id, 'ready');
          final startWindow = await store.window(id, 0, count: 2);
          final from = startWindow.text.indexOf('银狐');
          expect(from, greaterThanOrEqualTo(0));
          await store.saveQuote(await store.selection(id, from, from + 2));
          final distant = imported.units - 10;
          for (var i = 0; i < 40; i++) {
            await store.saveQuote(
              await store.selection(id, distant, distant + 2),
            );
          }
          expect((await store.quotes(id)).any((q) => q.start == from), isFalse);
          await tester.pumpWidget(
            RepaintBoundary(
              key: capture,
              child: BanduApp(store: store, library: scratch),
            ),
          );
          await _until(
            tester,
            () => find.text('原生划线 $name').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('原生划线 $name'));
          await _until(tester, () => _painted(tester).contains('银狐'));
          await _capture(
            capture,
            '${scratch.path}/${name.replaceAll('.', '-')}-painted.png',
          );

          // A real mouse selection crosses paragraphs; splitting TextSpans for
          // saved colours must not introduce source characters or lose endpoints.
          final paragraphs = tester
              .renderObjectList<RenderParagraph>(find.byType(RichText))
              .toList();
          final a = paragraphs.firstWhere(
            (p) => p.text.toPlainText().contains('银狐'),
          );
          final b = paragraphs.firstWhere(
            (p) => p.text.toPlainText().contains('林舟'),
          );
          Offset point(RenderParagraph p, String word, int delta) {
            final at = p.text.toPlainText().indexOf(word) + delta;
            return p.localToGlobal(
              p.getOffsetForCaret(TextPosition(offset: at), Rect.zero) +
                  const Offset(0, 8),
            );
          }

          final gesture = await tester.startGesture(
            point(a, '银狐', 0),
            kind: ui.PointerDeviceKind.mouse,
          );
          await tester.pump(const Duration(milliseconds: 50));
          await gesture.moveTo(point(b, '林舟', 2));
          await tester.pump();
          await gesture.up();
          final to = startWindow.text.indexOf('林舟') + 2;
          await _until(
            tester,
            () => find.text('原文 [$from, $to)').evaluate().isNotEmpty,
          );
          await tester.sendKeyDownEvent(
            LogicalKeyboardKey.controlLeft,
            physicalKey: PhysicalKeyboardKey.controlLeft,
            platform: 'windows',
          );
          await tester.sendKeyEvent(
            LogicalKeyboardKey.keyC,
            physicalKey: PhysicalKeyboardKey.keyC,
            platform: 'windows',
          );
          await tester.sendKeyUpEvent(
            LogicalKeyboardKey.controlLeft,
            physicalKey: PhysicalKeyboardKey.controlLeft,
            platform: 'windows',
          );
          await tester.pump();
          final chosen = await store.selection(id, from, to);
          final copied = await _readExpectedClipboard(
            tester,
            chosen.displayText,
          );

          await tester.tap(find.byTooltip('返回书架'));
          await _until(
            tester,
            () => find.text('原生划线 $name').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('原生划线 $name'));
          await _until(tester, () => _painted(tester).contains('银狐'));
          // Delete through the same public operation as the manager, then close
          // and reopen the reader to exercise persisted state and evicted groups.
          var page = await store.readingMarks(id);
          while (page.last.source.start != from) {
            page = await store.readingMarks(id, before: page.last.id);
          }
          await store.deleteReadingMark(id, page.last.id);
          await tester.tap(find.byTooltip('返回书架'));
          await _until(
            tester,
            () => find.text('原生划线 $name').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('原生划线 $name'));
          await _until(
            tester,
            () =>
                find.byType(EpubSurface).evaluate().isNotEmpty &&
                !_painted(tester).contains('银狐'),
          );
          for (var i = 0; i < 5; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(_painted(tester).contains('银狐'), false);
          await _capture(
            capture,
            '${scratch.path}/${name.replaceAll('.', '-')}-deleted.png',
          );
          expect(await store.readRanges(id, distant, distant + 2), isEmpty);
          expect(
            (await sha256.bind(path.openRead()).first).toString(),
            beforeHash,
          );
          expect(
            (await store
                    .customSelect(
                      'SELECT count(*) AS n FROM quotes WHERE book_id=$id',
                    )
                    .getSingle())
                .read<int>('n'),
            40,
          );
          expect(tester.takeException(), isNull);
          cases.add({
            'book': id,
            'name': name,
            'units': imported.units,
            'sourceSha256': beforeHash,
            'selection': [from, to],
            'copied': copied,
            'remainingHighlights': 40,
            'oldHighlightPainted': true,
            'deletedHighlightAbsent': true,
            'distantRangeUnread': true,
          });
          await tester.pumpWidget(const SizedBox());
        }
        await File('${scratch.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'cases': cases,
            'realRequests': 0,
            'clipboardValidation': 'exact platform write payload from real mouse and keyboard; OS clipboard unavailable on host',
            'mode': 'Windows Profile software rendering',
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
      } catch (error) {
        await File('${scratch.path}/error.txt').writeAsString('$error');
        rethrow;
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await tester.pumpWidget(const SizedBox());
        await store.close();
      }
    },
  );
}

String _painted(WidgetTester tester) =>
    paintedSourceMarks(tester).map((mark) => mark.text).join();

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 45)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (ready()) return;
  }
  throw StateError('Text highlight native condition timed out');
}

Future<String> _readExpectedClipboard(
  WidgetTester tester,
  String expected,
) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 3)) {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (data?.text == expected) return expected;
    } on PlatformException catch (error) {
      final message = '${error.code} ${error.message}'.toLowerCase();
      if (!message.contains('clipboard') ||
          !(message.contains('open') || message.contains('busy'))) {
        rethrow;
      }
    }
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  // Never put unrelated pre-existing system clipboard contents in the log.
  throw StateError('Selected source text did not reach the native clipboard');
}

Future<void> _capture(GlobalKey key, String path) async {
  final image =
      await (key.currentContext!.findRenderObject() as RenderRepaintBoundary)
          .toImage();
  try {
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    await File(path).writeAsBytes(bytes!.buffer.asUint8List());
  } finally {
    image.dispose();
  }
}
