import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_note_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;
import 'helpers/epub_navigation_scenario.dart' show revealTextPoint;
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'explicit auxiliary note opens and returns without AI or source changes at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-aux-ui-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        try {
          final book = (await tester.runAsync(() async {
            final source = await fixture(
              root,
              documents: [
                '<h1>正文开篇</h1><p>银狐读到<a href="../Notes/notes.xhtml#fox" role="doc-noteref">种族注释</a>后停下来思考。</p>',
              ],
              assets: {
                'OEBPS/Notes/notes.xhtml': utf8.encode(
                  '<html><body><p>别的秘密</p><aside id="fox"><p>银狐是河岸种族的一员。</p></aside><p>另一个结局</p></body></html>',
                ),
              },
              manifestExtra: '<item id="notes" href="Notes/notes.xhtml" media-type="application/xhtml+xml"/>',
            );
            return (await BookImportJob(
              store,
              Directory('${root.path}/managed/originals'),
            ).run('附属注释样本.epub', source.openRead())).bookId!;
          }))!;
          final before = (await tester.runAsync(() => store.window(book, 0)))!
              .text;
          await tester.pumpWidget(
            BanduApp(store: store, library: Directory('${root.path}/managed')),
          );
          await settleDatabase(tester);
          await revealControl(tester, find.text('附属注释样本'));
          await tester.tap(find.text('附属注释样本'));
          await settleDatabase(tester);
          expect(find.byType(EpubSurface), findsWidgets);
          await tester.tapAt(await revealTextPoint(tester, '种族注释'));
          await waitForRealUi(
            tester,
            () =>
                find.byType(EpubNotePage).evaluate().isNotEmpty &&
                find.text('银狐是河岸种族的一员。').evaluate().isNotEmpty,
          );
          expect(find.byType(EpubNotePage), findsOneWidget);
          expect(find.text('银狐是河岸种族的一员。'), findsOneWidget);
          expect(find.textContaining('别的秘密'), findsNothing);
          expect(find.textContaining('另一个结局'), findsNothing);
          await tester.pageBack();
          await settleDatabase(tester);
          expect(find.byType(EpubNotePage), findsNothing);
          expect(find.byType(EpubSurface), findsWidgets);
          final after = (await tester.runAsync(() => store.window(book, 0)))!
              .text;
          expect(after, before);
          expect(
            (await tester.runAsync(() => store.usageTotals()))!.attempts,
            0,
          );
          expect(after, isNot(contains('河岸种族的一员')));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() => root.delete(recursive: true));
        }
      },
    );
  }
  testWidgets('auxiliary text applies book filters locally', (tester) async {
    debugPrint('Auxiliary filter: preparing isolated fixture');
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bandu-aux-filter-'),
    ))!;
    try {
      final source = (await tester.runAsync(
        () => fixture(
          root,
          documents: ['<p>正文</p>'],
          manifestExtra: '<item id="notes" href="notes.xhtml" media-type="application/xhtml+xml"/>',
          assets: {
            'OEBPS/notes.xhtml': utf8.encode(
              '<html><body><p id="n">保留文字。广告内容。再保留。</p></body></html>',
            ),
          },
        ),
      ))!;
      await tester.pumpWidget(
        MaterialApp(
          home: EpubNotePage(
            path: source.path,
            target: const EpubTarget('OEBPS/notes.xhtml', 'n'),
            rules: const [TextFilterRule('广告内容。')],
          ),
        ),
      );
      debugPrint('Auxiliary filter: waiting for note page');
      await settleDatabase(tester);
      expect(find.textContaining('广告内容'), findsNothing);
      expect(find.textContaining('保留文字。'), findsOneWidget);
      expect(tester.takeException(), isNull);
      debugPrint('Auxiliary filter: assertions complete');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugPrint('Auxiliary filter: disposing fixture');
      await tester.runAsync(() => root.delete(recursive: true));
    }
  });
}
