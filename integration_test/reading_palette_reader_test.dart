import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/reading_preferences.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_repository_test.dart' show MemoryVault;
import 'analysis_reader_test.dart' show until, screenshot;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native book palette and indentation persist without changing other books or source',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('palette-v030-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final capture = GlobalKey(),
          library = Directory('${root.path}/originals');
      await library.create(recursive: true);
      final text =
          '第一章 夜读练习\n\n${List.generate(80, (i) => '第 $i 段，银狐在河边查看旧地图。旅人记下自己的疑问，等待更多原文证据。').join('\n\n')}';
      const secondText = '另一本书保留自己的排版。';
      final original = File('${library.path}/book-1.txt'),
          secondFile = File('${library.path}/book-2.txt');
      await original.writeAsString(text);
      await secondFile.writeAsString(secondText);
      final hash = (await sha256.bind(original.openRead()).first).toString();
      final secondHash = (await sha256.bind(secondFile.openRead()).first)
          .toString();
      tester.testTextInput.register();
      try {
        final book = await store.addBook('夜读原生样本', original.path),
            second = await store.addBook('保持默认的第二本书', secondFile.path);
        final assembler = BlockAssembler();
        await store.addBlocks(book, [
          ...assembler.add(text),
          ...assembler.finish(),
        ]);
        await store.addBlocks(second, [const TextBlock(0, 0, secondText)]);
        await store.addChapters(book, [
          ChapterEntry('夜读练习', '', 0, text.length),
        ]);
        await store.addChapters(second, [
          const ChapterEntry('正文', '', 0, secondText.length),
        ]);
        await store.setState(book, 'ready');
        await store.setState(second, 'ready');
        final middle = text.indexOf('第 30 段');
        await store.saveReadingState(
          book,
          ReadingState(offset: middle, fontSize: 22),
        );
        final quote = await store.selection(book, 80, 90);
        await store.saveQuote(quote);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: library,
              container: root,
              vault: MemoryVault(),
              requestFactory: () => throw StateError(
                'No transport is permitted in this local native test',
              ),
            ),
          ),
        );
        Future<void> open(int id) async {
          await until(
            tester,
            () async =>
                find.byKey(ValueKey('shelf-open-$id')).evaluate().isNotEmpty,
          );
          await tester.tap(find.byKey(ValueKey('shelf-open-$id')));
          await until(
            tester,
            () async =>
                find.byType(ContinuousReader).evaluate().isNotEmpty &&
                tester
                        .widget<ContinuousReader>(find.byType(ContinuousReader))
                        .bookId ==
                    id &&
                find.byType(EpubSurface).evaluate().isNotEmpty,
          );
          await tester.pumpAndSettle();
        }

        Future<void> shelf() async {
          await tester.tap(find.byTooltip('返回书架'));
          await until(
            tester,
            () async => find
                .byKey(ValueKey('shelf-open-$second'))
                .evaluate()
                .isNotEmpty,
          );
          await tester.pumpAndSettle();
        }

        await open(book);
        debugPrint('PALETTE_STEP first-book-open');
        await tester.tap(find.byTooltip('阅读排版'));
        await until(
          tester,
          () async => find.byType(ReadingPreferencesPage).evaluate().isNotEmpty,
        );
        final before = (await store.readingState(book)).offset;
        debugPrint('PALETTE_STEP preferences-open');
        expect(before, greaterThan(200));
        final scroll = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        Future<void> reveal(Finder target) async {
          await tester.scrollUntilVisible(target, 150, scrollable: scroll);
          await tester.ensureVisible(target);
          await tester.pumpAndSettle();
        }

        final indent = find.byKey(const ValueKey('reading-indent'));
        await reveal(indent);
        await tester.tap(indent);
        await tester.pumpAndSettle();
        await tester.tap(find.text('2 字宽').last);
        await tester.pumpAndSettle();
        final palette = find.byKey(const ValueKey('reading-palette'));
        await reveal(palette);
        await tester.tap(palette);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('夜间').last);
        await tester.tap(find.text('夜间').last);
        await tester.pumpAndSettle();
        final save = find.byKey(const ValueKey('save-reading-options'));
        await reveal(save);
        await tester.tap(save);
        debugPrint('PALETTE_STEP preferences-save');
        await until(
          tester,
          () async =>
              find.byType(ContinuousReader).evaluate().isNotEmpty &&
              tester
                      .widget<ContinuousReader>(find.byType(ContinuousReader))
                      .options
                      .background ==
                  0xff181c20,
        );
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 1));
        final after = (await store.readingState(book)).offset;
        debugPrint('PALETTE_STEP night-reader-ready');
        expect((after - before).abs(), lessThanOrEqualTo(120));
        final settings = await ShelfRepository(store, root).reading(book);
        expect(settings.firstLineIndent, 2);
        expect(settings.foreground, 0xffdfe4e0);
        await screenshot(capture, '${root.path}/night-reader.png');
        await shelf();
        await open(second);
        debugPrint('PALETTE_STEP second-book-open');
        final defaultOptions = tester
            .widget<ContinuousReader>(find.byType(ContinuousReader))
            .options;
        expect(defaultOptions.background, isNull);
        expect(defaultOptions.foreground, isNull);
        expect(defaultOptions.firstLineIndent, -1);
        await screenshot(capture, '${root.path}/second-book-default.png');
        await shelf();
        await open(book);
        debugPrint('PALETTE_STEP night-book-reopened');
        expect(
          tester
              .widget<ContinuousReader>(find.byType(ContinuousReader))
              .options,
          settings,
        );
        await screenshot(capture, '${root.path}/night-reopened.png');
        expect((await store.selection(book, 0, text.length)).text, text);
        expect((await store.quotes(book)).single.text, quote.text);
        expect((await store.usageTotals()).attempts, 0);
        expect((await sha256.bind(original.openRead()).first).toString(), hash);
        expect(
          (await sha256.bind(secondFile.openRead()).first).toString(),
          secondHash,
        );
        expect(tester.takeException(), isNull);
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'book': book,
            'secondBook': second,
            'sourceSha256': hash,
            'secondSha256': secondHash,
            'units': text.length,
            'sourcePositionBefore': before,
            'sourcePositionAfter': after,
            'maxAnchorDriftUnits': 120,
            'settings': settings.toJson(),
            'secondDefault': defaultOptions.toJson(),
            'reopenedSettingsPreserved': true,
            'realApiCalls': 0,
            'physicalTouchTested': false,
          }),
        );
      } catch (error) {
        await File('${root.path}/error.txt').writeAsString('$error');
        try {
          await screenshot(capture, '${root.path}/error.png');
        } catch (_) {}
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
