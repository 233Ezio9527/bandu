import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/text_search.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:bandu_reader/ui/text_filter_library.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'test-only';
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
    yield const ChatEvent(text: '## 当前片段\n\n银狐过桥，旅人读信。这里只复述提供的原文。');
    yield const ChatEvent(usage: 20, finish: 'stop');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    '20M dense-ad source: filter library, real selection, AI, bounded search, disable and backup restore',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('filters-v014-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final ai = AiRepository(store), capture = GlobalKey();
      final requests = <List<Map<String, String>>>[];
      Future<void> stage(String value) async {
        debugPrint('v014 stage: $value');
        await File('${scratch.path}/stage.txt')
            .writeAsString(value, flush: true);
      }

      tester.testTextInput.register();
      try {
        await stage(
          'generating and ingesting 20M source with dense literal ads',
        );
        final nonce = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
        final first = '银狐〔$nonce〕广告链接走过石桥。\n\n旅人广告链接读信归来。\n\n';
        final visibleFirst = first.replaceAll('广告链接', '');
        final visibleSelection = visibleFirst.trimRight();
        const line = '林舟广告链接走过田野，银狐广告链接留在石桥。\n\n';
        final original = File('${scratch.path}/originals/dense-20m.txt');
        await original.parent.create(recursive: true);
        final sink = original.openWrite();
        sink.write(first);
        var units = first.length;
        final chunk = line * 1000;
        while (units + chunk.length <= 20000000) {
          sink.write(chunk);
          units += chunk.length;
        }
        sink.write('尾' * (20000000 - units));
        units = 20000000;
        await sink.close();
        final book = await store.addBook('2000 万字符 · 文本过滤验证', original.path);
        await IngestJob().run(
          original.path,
          (b) => store.addBlocks(book, b),
          (_) {},
        );
        await store.setState(book, 'ready');
        final before = await store.selection(book, 0, first.length);
        await store.saveQuote(before);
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
        final old = await ai.create(before, profile, settings);
        await ai.save(old.update(content: '旧解释保留，不重新解析。', status: 'complete'));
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
        await _settle(tester);
        await _until(
          tester,
          () async => find.text('2000 万字符 · 文本过滤验证').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('2000 万字符 · 文本过滤验证'));
        await _until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await _settle(tester);
        await stage('saving filter through actual More menu');
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('本书过滤库'));
        await _until(
          tester,
          () async =>
              find.byKey(const ValueKey('filter-text')).evaluate().isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('filter-text')),
          '广告链接',
        );
        await _settle(tester);
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('filter-text')))
              .controller!
              .text,
          '广告链接',
        );
        await tester.tap(find.text('添加到过滤库'));
        await _settle(tester);
        await _reveal(tester, find.text('预览全书命中'));
        await tester.tap(find.text('预览全书命中'));
        await _settle(tester);
        await _until(tester, () async => find.text('取消预览').evaluate().isEmpty);
        await _capture(capture, '${scratch.path}/filter-preview.png');
        await _reveal(tester, find.text('保存并应用过滤'));
        await tester.tap(find.text('保存并应用过滤'));
        await _until(
          tester,
          () async =>
              find.byType(TextFilterLibrary).evaluate().isEmpty &&
              find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await _settle(tester);
        await _capture(capture, '${scratch.path}/filtered-reader.png');
        final after = await store.selection(book, 0, first.length);
        expect(after.text, before.text);
        expect(after.displayText, visibleFirst);
        await expectLater(ai.validateFilteredHistory(old), throwsStateError);
        final paragraphs = tester
            .renderObjectList<RenderParagraph>(
              find.descendant(
                of: find.byType(EpubSurface),
                matching: find.byType(RichText),
              ),
            )
            .where(
              (r) =>
                  r.text.toPlainText().startsWith('银狐') ||
                  r.text.toPlainText().startsWith('旅人'),
            )
            .toList();
        expect(paragraphs.length, 2);
        expect(paragraphs.first.text.toPlainText(), isNot(contains('广告链接')));
        Offset point(RenderParagraph p, int offset) => p.localToGlobal(
          p.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
              const Offset(0, 12),
        );
        final from = point(paragraphs.first, 0),
            to = point(paragraphs.last, '旅人广告链接读信归来。'.length);
        final drag = await tester.startGesture(
          from,
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 30));
        await drag.moveTo(to);
        await tester.pump();
        await drag.up();
        await _settle(tester);
        final trimmed = first.trimRight();
        expect(find.text('原文 [0, ${trimmed.length})'), findsOneWidget);
        expect(find.text(visibleSelection), findsOneWidget);
        await tester.sendKeyDownEvent(
          LogicalKeyboardKey.controlLeft,
          physicalKey: PhysicalKeyboardKey.controlLeft,
          platform: 'windows',
        );
        await tester.sendKeyEvent(
          LogicalKeyboardKey.keyC,
          physicalKey: PhysicalKeyboardKey.keyC,
          platform: 'windows',
        );
        await tester.sendKeyUpEvent(
          LogicalKeyboardKey.controlLeft,
          physicalKey: PhysicalKeyboardKey.controlLeft,
          platform: 'windows',
        );
        await _settle(tester);
        var clipboardVerified = false;
        for (var attempt = 0; attempt < 12; attempt++) {
          try {
            clipboardVerified =
                (await Clipboard.getData(Clipboard.kTextPlain))?.text ==
                visibleSelection;
          } on PlatformException {
            /* System clipboard can be temporarily unavailable. */
          }
          if (clipboardVerified) {
            break;
          }
          await tester.pump(const Duration(milliseconds: 150));
        }
        if (!clipboardVerified) {
          await tester.tap(find.text('复制'));
          await _settle(tester);
          for (var attempt = 0; attempt < 12; attempt++) {
            try {
              clipboardVerified =
                  (await Clipboard.getData(Clipboard.kTextPlain))?.text ==
                  visibleSelection;
            } on PlatformException {
              // Record unavailable native clipboard separately from app checks.
            }
            if (clipboardVerified) {
              break;
            }
            await tester.pump(const Duration(milliseconds: 150));
          }
        }
        if (!clipboardVerified) {
          expect(find.text('暂时无法写入系统剪贴板，请稍后再试。'), findsWidgets);
          await _capture(capture, '${scratch.path}/clipboard-unavailable.png');
        }
        await tester.tap(find.text('保存划线'));
        await _settle(tester);
        final quote = (await store.quotes(book)).first;
        expect(quote.text, trimmed);
        expect(quote.displayText, visibleSelection);
        await stage('explaining filtered selection without paid API');
        await tester.tap(find.text('解释选文'));
        await _until(
          tester,
          () async =>
              find.byType(ExplanationView).evaluate().isNotEmpty &&
              (await ai.history(book)).first.status == 'complete',
        );
        expect(requests.length, 1);
        expect(requests.single.toString(), isNot(contains('广告链接')));
        await _capture(capture, '${scratch.path}/filtered-ai.png');
        await stage('bounded result paging over dense filtered content');
        final access = TextSearchAccess(
          bookId: book,
          position: units,
          strict: false,
        );
        final searchWatch = Stopwatch()..start();
        final page = await store.searchText(access, '银狐');
        expect(page.hits.length, 20);
        expect(page.nextOffset, isNotNull);
        expect(page.hits.every((h) => !h.excerpt.text.contains('广告链接')), true);
        final next = await store.searchText(
          access,
          '银狐',
          after: page.nextOffset!,
        );
        expect(next.hits.length, 20);
        expect(next.hits.first.start, greaterThan(page.hits.last.start));
        searchWatch.stop();
        final middle = await store.windowAt(book, units ~/ 2);
        expect(middle.blocks.length, lessThanOrEqualTo(2));
        expect(middle.text, contains('广告链接'));
        expect(middle.maskedText, isNot(contains('广告链接')));
        await stage(
          'disable restores original text and re-enable persists in backup',
        );
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('本书过滤库'));
        await _settle(tester);
        await _reveal(tester, find.byType(SwitchListTile).first);
        await tester.tap(find.byType(SwitchListTile).first);
        await _settle(tester);
        await _reveal(tester, find.text('保存并应用过滤'), delta: -180);
        await tester.tap(find.text('保存并应用过滤'));
        await _until(
          tester,
          () async => find.byType(TextFilterLibrary).evaluate().isEmpty,
        );
        expect(
          (await store.selection(book, 0, first.length)).displayText,
          first,
        );
        await _settle(tester);
        await _capture(capture, '${scratch.path}/disabled-reader.png');
        await store.saveTextFilters(book, [const TextFilterRule('广告链接')]);
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester);
        final backup = LibraryBackup(store, scratch, scratch),
            work = Directory('${scratch.path}/backup-work');
        final archive = await backup.create(work);
        final preview = await backup.inspect(archive);
        await backup.activate(preview);
        final restoredRoot = await activeLibrary(scratch),
            restored = ReaderStore(File('${restoredRoot.path}/reader.sqlite'));
        try {
          expect((await restored.filterPolicy(book)).rules.single.text, '广告链接');
          expect((await restored.selection(book, 0, first.length)).text, first);
          expect(
            (await restored.quotes(book)).first.displayText,
            visibleSelection,
          );
          expect(
            (await AiRepository(restored).byId(old.id))!.content,
            old.content.isEmpty ? '旧解释保留，不重新解析。' : old.content,
          );
          await tester.pumpWidget(app(restored, restoredRoot));
          await _settle(tester);
          await tester.tap(find.text('2000 万字符 · 文本过滤验证'));
          await _until(
            tester,
            () async => find.byType(EpubSurface).evaluate().isNotEmpty,
          );
          await _settle(tester);
          await _capture(capture, '${scratch.path}/restored-reader.png');
          await tester.pumpWidget(const SizedBox.shrink());
          await _settle(tester);
        } finally {
          await restored.close();
        }
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'units': units,
            'realMouseSelectionVerified': true,
            'clipboardVerified': clipboardVerified,
            'clipboardUnavailableHandled': !clipboardVerified,
            'rawSourceAndQuotesRetained': true,
            'oldAffectedBranchRejected': true,
            'filteredAiInput': true,
            'simulatedRequests': requests.length,
            'realRequests': 0,
            'pagedSearchMilliseconds': searchWatch.elapsedMilliseconds,
            'disableAndRestoreVerified': true,
            'backupBytes': await archive.length(),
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
        rethrow;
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
  for (var i = 0; i < 480; i++) {
    await tester.pump(const Duration(milliseconds: 250));
    if (await condition()) return;
  }
  throw StateError('Native filter workflow timed out');
}

Future<void> _capture(GlobalKey key, String path) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(data.buffer.asUint8List());
  image.dispose();
}

Future<void> _reveal(
  WidgetTester tester,
  Finder finder, {
  double delta = 180,
}) async {
  await _settle(tester);
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      delta,
      scrollable: find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
  }
  await tester.ensureVisible(finder);
  await _settle(tester);
}
