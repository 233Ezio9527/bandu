import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/native.dart';

import 'helpers/real_ui_wait.dart';

Future<void> settleDatabase(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 80));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
  }
  // Process real SQLite/isolate responses between frames throughout settling.
  // A late chained query can show a new spinner after a previous one vanished.
  var idleFrames = 0;
  for (var i = 0; i < 200; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
        !tester.binding.hasScheduledFrame) {
      idleFrames++;
      if (idleFrames >= 3) return;
    } else {
      idleFrames = 0;
    }
  }
  fail('数据库响应或界面动画未在等待上限内完成');
}

Future<void> closeTestStore(WidgetTester tester, ReaderStore store) async {
  var done = false;
  final watch = Stopwatch()..start();
  final closing = store.close();
  closing.then(
    (_) => done = true,
    onError: (Object _, StackTrace _) {
      done = true;
    },
  );
  // Pending real-isolate replies can resume work in the fake widget-test zone.
  // Keep pumping both until graceful database shutdown has actually completed.
  for (
    var i = 0;
    i < 600 && !done && watch.elapsed < const Duration(seconds: 20);
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(done, true, reason: '数据库关闭尚未完成');
  await closing;
  if (watch.elapsed > const Duration(seconds: 5)) {
    debugPrint(
      'Database graceful shutdown completed after ${watch.elapsedMilliseconds} ms; both test clocks were pumped.',
    );
  }
}

void main() {
  testWidgets(
    'an empty book from the previous version shows a message instead of an endless spinner',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final id = await store.addBook('空文件', '/empty.txt');
      await store.setState(id, 'ready');
      await tester.pumpWidget(
        BanduApp(store: store, library: Directory.systemTemp),
      );
      await waitForRealUi(tester, () => find.text('空文件').evaluate().isNotEmpty);
      await tester.ensureVisible(find.text('空文件'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('空文件'));
      await waitForRealUi(
        tester,
        () => find.text('这本书没有可阅读的正文').evaluate().isNotEmpty,
      );
      expect(find.text('这本书没有可阅读的正文'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );

  testWidgets(
    'continuous cross-group pointer selection and saved source survive font reflow and reopen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final id = await store.addBook('连续阅读', '/source.txt');
      final bodies = List.generate(4, (i) => '第${i + 1}段，狐狸找到一张地图。\n\n');
      var offset = 0;
      await store.addBlocks(
        id,
        List.generate(4, (i) {
          final block = TextBlock(i, offset, bodies[i]);
          offset = block.end;
          return block;
        }),
      );
      await store.setState(id, 'ready');
      await tester.pumpWidget(
        BanduApp(store: store, library: Directory.systemTemp),
      );
      await settleDatabase(tester);
      await tester.tap(find.text('连续阅读'));
      await settleDatabase(tester);
      expect(find.byTooltip('下一阅读窗口'), findsNothing);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '下一章',
              ),
            )
            .onPressed,
        isNull,
      );
      final texts = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .where(
            (r) =>
                r.text.toPlainText().startsWith('第') &&
                r.text.toPlainText().contains('狐狸'),
          )
          .toList();
      expect(texts.length, 4);
      Offset point(RenderParagraph p, int n) => p.localToGlobal(
        p.getOffsetForCaret(TextPosition(offset: n), Rect.zero) +
            const Offset(0, 10),
      );
      final gesture = await tester.startGesture(
        point(texts[0], 3),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 40));
      await gesture.moveTo(point(texts[2], 9));
      await tester.pump();
      await gesture.up();
      await settleDatabase(tester);
      final end = bodies[0].length + bodies[1].length + 9;
      expect(find.text('原文 [3, $end)'), findsOneWidget);
      await tester.ensureVisible(find.text('保存划线'));
      await tester.pumpAndSettle();
      expect(find.text('保存划线').hitTestable(), findsOneWidget);
      await tester.tap(find.text('保存划线'));
      await settleDatabase(tester);
      expect(
        (await store.quotes(id)).single.text,
        bodies.join().substring(3, end),
      );
      await tester.tap(find.byTooltip('增大字号'));
      await settleDatabase(tester);
      expect(find.text('原文 [3, $end)'), findsOneWidget);
      await tester.tap(find.byTooltip('返回书架'));
      await settleDatabase(tester);
      expect((await store.readingState(id)).fontSize, 22);
      await tester.tap(find.text('连续阅读'));
      await settleDatabase(tester);
      expect(find.byKey(const ValueKey('chapter-scroll')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
