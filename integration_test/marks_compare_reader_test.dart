import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/reading_marks_page.dart';
import 'package:bandu_reader/ui/explanation_compare.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'local-test-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.capture);
  final void Function(List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    yield const ChatEvent(text: '## 新版说明\n\n银狐沿石桥前行。');
    yield const ChatEvent(usage: 20, finish: 'stop');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    '20M full reader: marks, old history comparison, narrowed live scope and backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('marks-v015-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final ai = AiRepository(store), capture = GlobalKey();
      final requests = <List<Map<String, String>>>[];
      Future<void> stage(String value) async {
        debugPrint('v015 stage: $value');
        await File('${scratch.path}/stage.txt')
            .writeAsString(value, flush: true);
      }

      Future<void> menu(String label) async {
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text(label));
        await _settle(tester);
      }

      tester.testTextInput.register();
      try {
        await stage('ingesting 20M source into isolated library');
        final original = File('${scratch.path}/originals/marks-20m.txt');
        await original.parent.create(recursive: true);
        final sink = original.openWrite();
        const line = '银狐走过石桥，林舟坐在桥边读信。\n\n';
        final chunk = line * 1000;
        var units = 0;
        while (units + chunk.length <= 20000000) {
          sink.write(chunk);
          units += chunk.length;
        }
        sink.write('尾' * (20000000 - units));
        await sink.close();
        units = 20000000;
        final book = await store.addBook('2000 万字符 · 阅读标记与版本', original.path);
        await IngestJob().run(
          original.path,
          (b) => store.addBlocks(book, b),
          (_) {},
        );
        await store.setState(book, 'ready');
        await store.addChapters(book, [
          const ChapterEntry('起始段', '', 0, 10000),
          const ChapterEntry('后方段', '', 10000, 20000000),
        ]);
        final future = await store.selection(book, 10000, 10016);
        await store.addReadingMark(
          future,
          kind: 'bookmark',
          label: '后方书签机密',
          note: '仅作回跳测试',
        );
        const profile = ApiProfile(
          id: 'fake',
          name: '本地模拟',
          baseUrl: 'https://example.com',
          model: 'fake',
          isDefault: true,
        );
        const settings = CompanionSettings(profileId: 'fake', recall: false);
        await ai.saveProfile(profile);
        await ai.saveSettings(book, settings);
        final old = await ai.create(future, profile, settings);
        await ai.save(old.update(content: '旧版说明机密', status: 'complete'));
        Widget app(ReaderStore database, Directory root) => RepaintBoundary(
          key: capture,
          child: BanduApp(
            store: database,
            library: Directory('${root.path}/originals'),
            container: root,
            vault: _Vault(),
            requestFactory: () => _Request(requests.add),
          ),
        );
        await tester.pumpWidget(app(store, scratch));
        await _until(
          tester,
          () async => find.text('2000 万字符 · 阅读标记与版本').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('2000 万字符 · 阅读标记与版本'));
        await _until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await _settle(tester);
        await _until(
          tester,
          () => store.permitsSource(
            book,
            const SourceRange(0, 80),
            visible: const [],
            position: units,
          ),
        );
        await stage('adding a bookmark through reader menu');
        await menu('添加书签');
        await tester.enterText(find.byType(TextField).first, '起点书签');
        await tester.tap(find.widgetWithText(FilledButton, '保存'));
        await _settle(tester);
        expect((await store.readingMarks(book)).length, 2);
        await menu('书签、划线与笔记');
        await _until(
          tester,
          () async => find.text('主动查看这条阅读标记').evaluate().isNotEmpty,
        );
        expect(find.text('后方书签机密'), findsNothing);
        await _capture(capture, '${scratch.path}/marks-folded.png');
        await tester.tap(find.text('主动查看这条阅读标记'));
        await _settle(tester);
        final futureCard = find.ancestor(
          of: find.text('后方书签机密'),
          matching: find.byType(Card),
        );
        await _reveal(
          tester,
          find.descendant(of: futureCard, matching: find.text('回到原文')),
        );
        await tester.tap(
          find.descendant(of: futureCard, matching: find.text('回到原文')),
        );
        await _until(
          tester,
          () async =>
              find.byType(ReadingMarksPage).evaluate().isEmpty &&
              find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await _settle(tester);
        await stage(
          'saving a note and generating a simulated explanation at later source',
        );
        await _reveal(tester, find.text('写笔记'));
        await tester.tap(find.text('写笔记'));
        await _settle(tester);
        await tester.enterText(find.byType(TextField).first, '桥边的动作');
        await tester.enterText(find.byType(TextField).last, '读信时为什么停在这里？');
        await tester.tap(find.widgetWithText(FilledButton, '保存'));
        await _settle(tester);
        await tester.tap(find.text('解释选文'));
        await _until(
          tester,
          () async =>
              (await ai.history(book))
                  .any((r) => r.id != old.id && r.status == 'complete'),
        );
        await _settle(tester);
        expect(requests.length, 1);
        await _until(
          tester,
          () => store.permitsSource(
            book,
            SourceRange(future.start, future.end),
            visible: const [],
            position: units,
          ),
        );
        await stage(
          'comparing old and new Markdown without overwriting history',
        );
        await tester.tap(find.byTooltip('解释历史'));
        await _until(
          tester,
          () async => find.byType(Checkbox).evaluate().length == 2,
        );
        await tester.tap(find.byType(Checkbox).first);
        await tester.tap(find.byType(Checkbox).last);
        await _settle(tester);
        await tester.tap(find.text('对比 2/2'));
        await _until(
          tester,
          () async => find.byType(ExplanationComparison).evaluate().isNotEmpty,
        );
        await _settle(tester);
        expect(find.text('旧版说明机密'), findsOneWidget);
        expect(find.textContaining('银狐沿石桥前行'), findsOneWidget);
        await _capture(capture, '${scratch.path}/comparison.png');
        await tester.pageBack();
        await _settle(tester);
        await tester.pageBack();
        await _settle(tester);
        await stage(
          'returning before the later read range must fold live output without another SSE event',
        );
        await menu('书签、划线与笔记');
        await _until(
          tester,
          () async => find.text('起点书签').evaluate().isNotEmpty,
        );
        final startCard = find.ancestor(
          of: find.text('起点书签'),
          matching: find.byType(Card),
        );
        await _reveal(
          tester,
          find.descendant(of: startCard, matching: find.text('回到原文')),
        );
        await tester.tap(
          find.descendant(of: startCard, matching: find.text('回到原文')),
        );
        await _until(
          tester,
          () async => find.byType(ReadingMarksPage).evaluate().isEmpty,
        );
        await _until(
          tester,
          () async => find.text('主动查看这条旧记录').evaluate().isNotEmpty,
        );
        expect(find.textContaining('银狐沿石桥前行'), findsNothing);
        expect(requests.length, 1);
        await _capture(capture, '${scratch.path}/live-folded.png');
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await stage('full backup and independent restored database checks');
        await store.waitForRecall(book);
        final backup = LibraryBackup(store, scratch, scratch);
        final archive = await backup.create(
          Directory('${scratch.path}/backup-work'),
        );
        final preview = await backup.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect((await restored.readingMarks(book)).length, 3);
          expect(
            (await restored.readingMarks(book, kind: 'note')).single.note,
            '读信时为什么停在这里？',
          );
          expect((await AiRepository(restored).history(book)).length, 2);
          expect(
            (await AiRepository(restored).byId(old.id))!.content,
            '旧版说明机密',
          );
          expect(
            (await restored.selection(book, 10000, 10016)).text,
            future.text,
          );
          expect(
            await restored.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        } finally {
          await restored.close();
        }
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'units': units,
            'marks': 3,
            'explanations': 2,
            'scopeRefoldWithoutNewStream': true,
            'actualReadBeforeReturnVerified': true,
            'simulatedRequests': requests.length,
            'realRequests': 0,
            'backupBytes': await archive.length(),
            'schema': preview.metadata['schema'],
            'mode': 'Windows Profile software rendering',
            'rssMiB': ProcessInfo.currentRss / 1048576,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
        await stage('verified');
      } catch (e) {
        await File('${scratch.path}/error.txt').writeAsString('$e');
        try {
          await _capture(capture, '${scratch.path}/error.png');
        } catch (_) {}
        throw StateError(
          'Native marks workflow failed; original details saved in ${scratch.path}/error.txt',
        );
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        await store.close();
      }
    },
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _until(
  WidgetTester tester,
  Future<bool> Function() condition,
) async {
  final elapsed = Stopwatch()..start();
  for (
    var i = 0;
    i < 480 && elapsed.elapsed < const Duration(seconds: 60);
    i++
  ) {
    await tester.pump(const Duration(milliseconds: 250));
    if (await condition()) return;
  }
  throw StateError('Native marks workflow timed out');
}

Future<void> _reveal(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 30; i++) {
    if (target.evaluate().isNotEmpty) {
      await tester.ensureVisible(target);
      await _settle(tester);
      if (target.hitTestable().evaluate().isNotEmpty) return;
    }
    final scroll = find
        .ancestor(of: target, matching: find.byType(SingleChildScrollView))
        .first;
    if (scroll.evaluate().isEmpty) {
      final scrollables = find.byType(Scrollable);
      if (scrollables.evaluate().length == 1) {
        await tester.scrollUntilVisible(
          target,
          240,
          scrollable: scrollables.first,
          maxScrolls: 20,
        );
        await _settle(tester);
        continue;
      }
      throw StateError('Cannot reveal native control');
    }
    await tester.drag(scroll, const Offset(0, -300));
    await _settle(tester);
  }
  throw StateError('Native control remained out of view');
}

Future<void> _capture(GlobalKey key, String path) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(data.buffer.asUint8List());
  image.dispose();
}
