import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/ui/reader_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const first = '第一段有一只狐狸。\n';
  const second = '第二段它把地图放回桌上。\n';
  final window = ReadingWindow(7, [
    const TextBlock(12, 40960, first),
    TextBlock(13, 40960 + first.length, second),
  ]);

  testWidgets(
    'real mouse drag crosses paragraph and storage block with exact source',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SourceSelection? chosen;
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText =
                (call.arguments as Map<dynamic, dynamic>)['text'] as String;
          }
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': copiedText != null};
          }
          if (call.method == 'Clipboard.getData') return {'text': copiedText};
          return null;
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReaderSurface(
              window: window,
              onSelection: (selection) => chosen = selection,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final editable = tester
          .state<EditableTextState>(find.byType(EditableText))
          .renderEditable;
      Offset caret(int offset) => editable.localToGlobal(
        editable.getLocalRectForCaret(TextPosition(offset: offset)).center,
      );
      const from = 2;
      final to = first.length + 7;
      final gesture = await tester.startGesture(
        caret(from),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 30));
      await gesture.moveTo(caret(to));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(chosen, isNotNull);
      expect(chosen!.text, window.text.substring(from, to));
      expect(chosen!.start, 40960 + from);
      expect(chosen!.end, 40960 + to);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(copiedText, chosen!.text);
    },
  );

  testWidgets('source highlight is revealed again after font reflow', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final source = '${'这是第一行，用于检查滚动和字号调整。\n' * 70}目标段落。\n后续内容。';
    final window = ReadingWindow(1, [TextBlock(0, 0, source)]);
    final quote = window.select(source.indexOf('目标'), source.indexOf('后续'));
    Widget surface(double font) => MaterialApp(
      home: Scaffold(
        body: ReaderSurface(
          window: window,
          highlight: quote,
          fontSize: font,
          onSelection: (_) {},
        ),
      ),
    );
    await tester.pumpWidget(surface(18));
    await tester.pumpAndSettle();
    final before = tester
        .widget<SingleChildScrollView>(
          find.byKey(const ValueKey('text-scroll')),
        )
        .controller!
        .offset;
    expect(before, greaterThan(0));
    await tester.pumpWidget(surface(28));
    await tester.pumpAndSettle();
    final after = tester
        .widget<SingleChildScrollView>(
          find.byKey(const ValueKey('text-scroll')),
        )
        .controller!
        .offset;
    expect(after, greaterThan(before));
    expect(
      tester
          .widget<SelectableText>(find.byType(SelectableText))
          .textSpan!
          .toPlainText(),
      source,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'restores a source position inside a window and retains it after font changes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const paragraph = '林舟沿着河岸向前走，小狐狸一直跟在她的身后。\n';
      final window = ReadingWindow(1, [TextBlock(0, 0, paragraph * 120)]);
      final target = paragraph.length * 70;
      int? reported;
      Widget surface(String session, double font, int offset) => MaterialApp(
        home: Scaffold(
          body: ReaderSurface(
            key: ValueKey(session),
            window: window,
            fontSize: font,
            initialOffset: offset,
            onPosition: (value) => reported = value,
            onSelection: (_) {},
          ),
        ),
      );
      await tester.pumpWidget(surface('first', 20, target));
      await tester.pumpAndSettle();
      expect(reported, closeTo(target, paragraph.length));
      final saved = reported!;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(surface('reopen', 20, saved));
      await tester.pumpAndSettle();
      expect(reported, closeTo(saved, paragraph.length));
      final beforeFont = reported!;
      await tester.pumpWidget(surface('reopen', 28, saved));
      await tester.pumpAndSettle();
      expect(reported, closeTo(beforeFont, paragraph.length));
      expect(tester.takeException(), isNull);
    },
  );

  for (final viewport in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(1280, 800),
  ]) {
    testWidgets('reader wraps and selects on $viewport', (tester) async {
      await tester.binding.setSurfaceSize(viewport);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReaderSurface(window: window, onSelection: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SelectableText), findsOneWidget);
    });
  }
}
