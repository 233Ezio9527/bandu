import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/chapter_sheet.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    testWidgets(
      'TXT directory returns preserve two actual source positions; ordinary chapter buttons do not add return history $platform',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-txt-return-ui-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final titles = ['第一章 起点', '第二章 中途', '第三章 终点'];
        final text = List.generate(
          3,
          (chapter) =>
              '${titles[chapter]}\n${List.generate(100, (line) => '第${chapter + 1}段第$line行，河边的读者看见一只银狐，继续沿着原来的道路前行。').join('\n\n')}\n\n',
        ).join();
        final id = (await tester.runAsync(() async {
          final result = await BookImportJob(
            store,
            Directory('${root.path}/originals'),
          ).run('目录返回.txt', Stream.value(utf8.encode(text)));
          expect(result.status, BookImportStatus.imported, reason: result.error);
          final id = result.bookId!;
          await store.saveAnalysisOptions(id, 'none', '');
          return id;
        }))!;
        var requests = 0;
        ContinuousReader? reader() =>
            find.byType(ContinuousReader).evaluate().length == 1
            ? tester.widget<ContinuousReader>(find.byType(ContinuousReader))
            : null;
        final back = find.text('返回跳转前');
        Future<void> click(Finder control) async {
          await tester.ensureVisible(control);
          await tester.pumpAndSettle();
          expect(control.hitTestable(), findsOneWidget);
          await tester.tap(control);
        }

        Future<void> jump(int ordinal) async {
          await click(find.byTooltip('章节目录'));
          await waitForRealUi(
            tester,
            () =>
                find.byType(ChapterSheet).evaluate().isNotEmpty &&
                find.text(titles[ordinal]).evaluate().isNotEmpty,
          );
          final item = find.descendant(
            of: find.byType(ChapterSheet),
            matching: find.text(titles[ordinal]),
          );
          await click(item);
          await waitForRealUi(
            tester,
            () =>
                find.byType(ChapterSheet).evaluate().isEmpty &&
                reader()?.chapter.ordinal == ordinal,
          );
          await tester.pumpAndSettle();
        }

        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('No network in navigation test');
              },
            ),
          );
          final open = find.byKey(ValueKey('shelf-open-$id'));
          await waitForRealUi(tester, () => open.evaluate().isNotEmpty);
          await click(open);
          await waitForRealUi(tester, () => reader()?.chapter.ordinal == 0);
          await tester.pumpAndSettle();
          final origin = reader()!.targetOffset;
          expect(back, findsNothing);
          await jump(2);
          final secondOrigin = reader()!.targetOffset;
          expect(back, findsOneWidget);
          await jump(1);
          expect(back, findsOneWidget);
          await click(back);
          await waitForRealUi(
            tester,
            () =>
                reader()?.chapter.ordinal == 2 &&
                reader()?.targetOffset == secondOrigin,
          );
          expect(back, findsOneWidget);
          await click(back);
          await waitForRealUi(
            tester,
            () =>
                reader()?.chapter.ordinal == 0 &&
                reader()?.targetOffset == origin &&
                back.evaluate().isEmpty,
          );
          await click(find.byTooltip('下一章'));
          await waitForRealUi(tester, () => reader()?.chapter.ordinal == 1);
          expect(back, findsNothing);
          await click(find.byTooltip('上一章'));
          await waitForRealUi(tester, () => reader()?.chapter.ordinal == 0);
          expect(back, findsNothing);
          expect(requests, 0);
          final result = (await tester.runAsync(() async {
            final chapters = await store.chapters(id);
            expect(chapters, hasLength(3));
            final middle = chapters[1];
            final unseen = middle.start + (middle.end - middle.start) * 3 ~/ 4;
            final gaps = await store.readRanges(id, unseen, middle.end - 30);
            final usage = await store
                .customSelect('SELECT COUNT(*) n FROM ai_usage_attempts')
                .getSingle();
            final source = await store.selection(id, 0, text.length);
            return (gaps, usage.read<int>('n'), source.text);
          }))!;
          expect(
            result.$1,
            isEmpty,
            reason: 'Directory/return navigation must not mark skipped source as read',
          );
          expect(result.$2, 0);
          expect(result.$3, text);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() async {
            final physical = await root.resolveSymbolicLinks();
            expect(physical, root.absolute.path);
            expect(
              root.parent.absolute.path,
              Directory.systemTemp.absolute.path,
            );
            expect(
              root.path.split(Platform.pathSeparator).last,
              startsWith('bandu-txt-return-ui-'),
            );
            await root.delete(recursive: true);
          });
        }
      },
      variant: TargetPlatformVariant({platform}),
    );
  }
}
