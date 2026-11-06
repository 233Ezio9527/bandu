import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/book_versions_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'complete reader opens retained source with version banner $platform $size',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          addTearDown(tester.view.resetDevicePixelRatio);
          addTearDown(tester.view.resetPhysicalSize);
          final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bandu-version-reader-ui-'),
          ))!;
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final ids = (await tester.runAsync(() async {
            final originals = Directory('${root.path}/originals');
            const text = '第一章 河岸\n银狐沿河岸前行，在桥边等候失散的朋友。\n';
            final old = await BookImportJob(
              store,
              originals,
            ).run('版本阅读.txt', Stream.value(utf8.encode(text)));
            final next = await BookImportJob(store, originals).run(
              '版本阅读.txt',
              Stream.value(utf8.encode('新增序言。\n$text')),
              updateBookId: old.bookId,
            );
            expect(next.updated, true, reason: next.error);
            return (old.bookId!, next.bookId!);
          }))!;
          var requests = 0;
          int? displayed() => find.byType(EpubSurface).evaluate().length == 1
              ? tester
                    .widget<EpubSurface>(find.byType(EpubSurface))
                    .window
                    .bookId
              : null;
          try {
            await tester.pumpWidget(
              BanduApp(
                store: store,
                library: Directory('${root.path}/originals'),
                container: root,
                requestFactory: () {
                  requests++;
                  throw StateError('Network forbidden');
                },
              ),
            );
            await waitForRealUi(
              tester,
              () => find
                  .byKey(ValueKey('shelf-open-${ids.$2}'))
                  .evaluate()
                  .isNotEmpty,
            );
            expect(find.byKey(ValueKey('shelf-open-${ids.$1}')), findsNothing);
            await tester.ensureVisible(
              find.byKey(ValueKey('shelf-open-${ids.$2}')),
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(ValueKey('shelf-open-${ids.$2}')).hitTestable(),
              findsOneWidget,
            );
            await tester.tap(find.byKey(ValueKey('shelf-open-${ids.$2}')));
            await waitForRealUi(tester, () => displayed() == ids.$2);
            await tester.pumpAndSettle();
            await tester.tap(find.byTooltip('更多'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('原文版本'));
            await waitForRealUi(
              tester,
              () =>
                  find.byType(BookVersionsPage).evaluate().isNotEmpty &&
                  find
                      .byKey(ValueKey('source-version-${ids.$1}'))
                      .evaluate()
                      .isNotEmpty,
            );
            await tester.pumpAndSettle();
            await tester.ensureVisible(
              find.byKey(ValueKey('source-version-${ids.$1}')),
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(ValueKey('source-version-${ids.$1}')).hitTestable(),
              findsOneWidget,
            );
            await tester.tap(find.byKey(ValueKey('source-version-${ids.$1}')));
            await waitForRealUi(tester, () => displayed() == ids.$1);
            await tester.pumpAndSettle();
            expect(find.textContaining('正在阅读保留的旧原文'), findsOneWidget);
            expect(requests, 0);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await closeTestStore(tester, store);
            await tester.runAsync(() => root.delete(recursive: true));
          }
        },
        variant: TargetPlatformVariant.only(platform),
      );
    }
  }
}
