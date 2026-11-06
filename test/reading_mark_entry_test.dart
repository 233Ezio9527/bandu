import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'saving a bookmark keeps both floating quick entries clickable at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        try {
          final book = await store.addBook('保存反馈测试', '/test.txt');
          await store.addBlocks(book, [
            TextBlock(0, 0, '银狐守着石桥，林舟沿小路归来。\n\n' * 80),
          ]);
          await store.setState(book, 'ready');
          await tester.pumpWidget(
            BanduApp(store: store, library: Directory.systemTemp),
          );
          await settleDatabase(tester);
          await tester.ensureVisible(find.text('保存反馈测试'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('保存反馈测试'));
          await settleDatabase(tester);
          await tester.tap(find.byTooltip('更多'));
          await tester.pumpAndSettle();
          await tester.ensureVisible(find.text('添加书签'));
          await tester.pumpAndSettle();
          expect(find.text('添加书签').hitTestable(), findsOneWidget);
          await tester.tap(find.text('添加书签'));
          await settleDatabase(tester);
          expect(find.text('书签内容'), findsOneWidget);
          await tester.enterText(find.byType(TextField).first, '书签名称');
          await tester.tap(find.widgetWithText(FilledButton, '保存'));
          await settleDatabase(tester);
          expect((await store.readingMarks(book)).single.label, '书签名称');
          expect(find.text('解释选文').hitTestable(), findsOneWidget);
          expect(
            find.byKey(const ValueKey('explain-visible')).hitTestable(),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('book-ideas')).hitTestable(),
            findsOneWidget,
          );
          expect(find.byType(SnackBar), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await store.close();
        }
      },
    );
  }
}
