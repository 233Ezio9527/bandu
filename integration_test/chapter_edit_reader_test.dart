import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/chapter_editor_page.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'analysis_reader_test.dart' show until, screenshot;
import '../test/ai_repository_test.dart' show MemoryVault;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native manual chapter editing retains source, marks and split anchor',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('chapter-edit-v029-');
      final original = File('${root.path}/originals/book.txt');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final capture = GlobalKey();
      const text = '第一章 河边\n\n旅人正在观察一幅旧地图。\n\n第二节候选\n\n银狐等待他的回答。';
      final split = text.indexOf('第二节候选');
      await original.parent.create(recursive: true);
      await original.writeAsString(text);
      final hash = (await sha256.bind(original.openRead()).first).toString();
      tester.testTextInput.register();
      try {
        final id = await store.addBook('目录原生样本', original.path);
        await store.addBlocks(id, [const TextBlock(0, 0, text)]);
        await store.addChapters(id, [
          const ChapterEntry('原目录', '', 0, text.length),
        ]);
        await store.setState(id, 'ready');
        await store.markRead(id, [const SourceRange(0, 10)]);
        final quote = await store.selection(id, split, split + 2);
        await store.saveQuote(quote);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: original.parent,
              container: root,
              vault: MemoryVault(),
              requestFactory: () => throw StateError(
                'This local test cannot use a network transport',
              ),
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        // Canonical selection injection validates entry plumbing, independently
        // of the earlier native pointer-selection and cross-block tests.
        tester
            .widget<ContinuousReader>(find.byType(ContinuousReader))
            .onSelection(quote);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('手动编辑目录'));
        await tester.tap(find.text('手动编辑目录'));
        await until(
          tester,
          () async =>
              find.byType(ChapterEditorPage).evaluate().isNotEmpty &&
              find.text('原目录').evaluate().isNotEmpty,
        );
        final readBefore = [
          for (final r in await store.readRanges(id, 0, text.length))
            [r.start, r.end],
        ];
        await tester.tap(find.byTooltip('编辑第 1 节'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('在选定位置拆分'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '河边的新章节');
        await tester.tap(find.text('保存'));
        await until(
          tester,
          () async => find.text('河边的新章节').evaluate().isNotEmpty,
        );
        final splitChapters = await store.chapters(id);
        expect(splitChapters.map((c) => [c.start, c.end]), [
          [0, split],
          [split, text.length],
        ]);
        await tester.tap(find.byTooltip('编辑第 1 节'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('与下一章合并'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await until(
          tester,
          () async =>
              (await store.chapters(id)).length == 1 &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.tap(find.text('撤销上次'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认'));
        await until(
          tester,
          () async => find.text('河边的新章节').evaluate().isNotEmpty,
        );
        final readAfterEditor = [
          for (final r in await store.readRanges(id, 0, text.length))
            [r.start, r.end],
        ];
        expect(readAfterEditor, readBefore);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/editor-after-undo.png');
        await tester.tap(find.byTooltip('返回阅读'));
        await until(
          tester,
          () async =>
              find.byType(ContinuousReader).evaluate().isNotEmpty &&
              tester
                      .widget<ContinuousReader>(find.byType(ContinuousReader))
                      .chapter
                      .end ==
                  split,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/reader-return.png');
        expect((await store.selection(id, 0, text.length)).text, text);
        expect((await store.quotes(id)).single.text, quote.text);
        expect((await store.usageTotals()).attempts, 0);
        expect((await sha256.bind(original.openRead()).first).toString(), hash);
        expect(tester.takeException(), isNull);
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'sourceSha256': hash,
            'book': id,
            'split': split,
            'units': text.length,
            'readBefore': readBefore,
            'readAfterEditor': readAfterEditor,
            'readerDisplayedRange': [0, split],
            'actualPointerSelectionTestedHere': false,
            'realApiCalls': 0,
            'chapterRanges': [
              for (final c in await store.chapters(id)) [c.start, c.end],
            ],
            'analysisRevision': (await store.analysisOptions(id)).revision,
          }),
        );
      } catch (error) {
        await File('${root.path}/error.txt').writeAsString('$error');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await store.close();
      }
    },
  );
}
