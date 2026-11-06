import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/epub_presentation.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/ui/reader_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const text = '章节标题\n\n同样文字在第一段。\n\n同样文字在第二段。\n\n';
  final second = text.indexOf('同样文字在第二');
  final window = ReadingWindow(
    3,
    [const TextBlock(0, 4096, text)],
    epubPath: '/book.epub',
    presentation: [
      const EpubRun(
        4096,
        4100,
        EpubStyle(scale: 1.7, bold: true, align: 'center'),
      ),
      EpubRun(4100, 4096 + text.length, const EpubStyle(indent: 2)),
    ],
  );

  for (final reverse in [false, true]) {
    testWidgets(
      'EPUB real ${reverse ? 'reverse' : 'forward'} selection crosses paragraphs and generated indentation',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(900, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        SourceSelection? chosen;
        var savedHighlights = <SourceRange>[];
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
        Widget app(double font) => MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: Scaffold(
            body: ReaderSurface(
              window: window,
              fontSize: font,
              onSelection: (s) => chosen = s,
              savedHighlights: savedHighlights,
            ),
          ),
        );
        await tester.pumpWidget(app(20));
        await tester.pumpAndSettle();
        final paragraphs = tester
            .renderObjectList<RenderParagraph>(find.byType(RichText))
            .where((r) => r.text.toPlainText().contains('同样文字'))
            .toList();
        expect(paragraphs.length, 2);
        Offset point(RenderParagraph p, int offset) => p.localToGlobal(
          p.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
              const Offset(0, 12),
        );
        final a = point(
          paragraphs[0],
          4,
        ); // generated two em spaces + two source characters
        final b = point(paragraphs[1], 8);
        final gesture = await tester.startGesture(
          reverse ? b : a,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 30));
        await gesture.moveTo(reverse ? a : b);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(chosen, isNotNull);
        final expectedStart = text.indexOf('同样文字') + 2;
        final expectedEnd = second + 6;
        expect(chosen!.start, 4096 + expectedStart);
        expect(chosen!.end, 4096 + expectedEnd);
        expect(chosen!.text, text.substring(expectedStart, expectedEnd));
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(copied, chosen!.text);
        final selectedBeforePaint = chosen!;
        savedHighlights = [
          SourceRange(4096 + expectedStart, 4096 + expectedEnd),
        ];
        await tester.pumpWidget(app(20));
        await tester.pumpAndSettle();
        expect(chosen!.start, selectedBeforePaint.start);
        expect(chosen!.end, selectedBeforePaint.end);
        copied = null;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(copied, selectedBeforePaint.text);
        final heading = tester
            .renderObjectList<RenderParagraph>(find.byType(RichText))
            .firstWhere((r) => r.text.toPlainText() == '章节标题');
        expect(heading.textAlign, TextAlign.center);
        final span = (heading.text as TextSpan).children!.single as TextSpan;
        final actual = span.children!.single as TextSpan;
        expect(actual.style!.fontSize, 34);
        expect(actual.style!.fontWeight, FontWeight.bold);
        final beforeReflow = chosen!.text;
        await tester.pumpWidget(app(28));
        await tester.pumpAndSettle();
        expect(chosen!.text, beforeReflow);
        expect(chosen!.start, 4096 + expectedStart);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('EPUB layout and source reveal at $size after font reflow', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Widget app(double font) => MaterialApp(
        home: Scaffold(
          body: ReaderSurface(
            window: window,
            fontSize: font,
            initialOffset: 4096 + second,
            highlight: window.select(second, second + 4),
            onSelection: (_) {},
          ),
        ),
      );
      await tester.pumpWidget(app(20));
      await tester.pumpAndSettle();
      await tester.pumpWidget(app(28));
      await tester.pumpAndSettle();
      final target = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .firstWhere((r) => r.text.toPlainText().contains('第二段'));
      expect(
        target.localToGlobal(Offset.zero).dy,
        inInclusiveRange(0, size.height),
      );
      expect(tester.takeException(), isNull);
    });
  }
}
