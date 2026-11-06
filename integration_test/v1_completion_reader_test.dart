import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/markdown_source_table.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../test/helpers/picker_stub.dart';
import 'analysis_reader_test.dart' show screenshot, until;
import 'reader_navigation_scenarios.dart' show nativePdfNavigationScenario;
import 'native_warm_up_binding.dart';

const nativeV058Screenshots = [
  '01-batch-api-mode.png',
  '02-first-precommit-preview.png',
  '03-per-book-api-mode.png',
  '04-shelf-list-sort.png',
  '05-batch-group-tags.png',
  '06-author-classification.png',
  '07-real-cover-crop.png',
  '08-saved-cover.png',
  '09-reader-coordinated-theme.png',
  '10-panel-collapsed-stream.png',
  '11-toolbar-edge-chrome.png',
  '12-reopened-reader.png',
];

const nativeV058MarkdownScreenshots = [
  '01-markdown-precommit.png',
  '02-markdown-structures.png',
  '03-markdown-page-window.png',
];

const nativeV058RestoredApiScreenshots = [
  '01-restored-keyless-reader.png',
  '02-explicit-keyless-refused.png',
  '03-restored-api-edit.png',
  '04-restored-book-bind.png',
  '05-restored-explicit-response.png',
];

class _FixtureVault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'synthetic-native-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

/// This transport never calls HttpClient or its superclass stream. The outer
/// real usage/dispatch coordinator still executes its normal guards.
class _FixtureResponse extends ChatRequest {
  final finish = Completer<void>();
  final calls = <Map<String, Object?>>[];
  bool finished = false;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    if (beforeDispatch != null) await beforeDispatch!();
    expect(key, 'synthetic-native-only');
    final envelope = jsonDecode(messages.last['content']!) as Map;
    // Default recall adds a bounded envelope even when it finds no records.
    // Keep exercising that production path and inspect its actual request.
    final packet = envelope['本轮请求'] is String
        ? jsonDecode(envelope['本轮请求'] as String) as Map
        : envelope;
    final source = packet['选文'] ?? packet['原文'];
    expect(source, isA<String>());
    calls.add({
      'profile': profile.id,
      'model': profile.model,
      'source': source,
      'messageCount': messages.length,
    });
    yield const ChatEvent(text: '## 本地合成解释\n\n银狐沿河行走。');
    await finish.future;
    if (cancelled) return;
    finished = true;
    yield const ChatEvent(
      text: '\n\n面板收起后流式回答仍然保留。',
      usage: 12,
      finish: 'stop',
    );
  }

  void complete() {
    if (!finish.isCompleted) finish.complete();
  }

  @override
  void cancel() {
    super.cancel();
    complete();
  }
}

Future<void> _revealNative(WidgetTester tester, Finder finder) async {
  // Await an asynchronous route/query before deciding it is an unmounted lazy
  // list child. Shelf rows and popup menus need no ListView at all.
  await until(
    tester,
    () async =>
        finder.evaluate().isNotEmpty ||
        find.byType(ListView).evaluate().isNotEmpty,
  );
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      120,
      scrollable: find
          .descendant(
            of: find.byType(ListView).last,
            matching: find.byType(Scrollable),
          )
          .first,
      maxScrolls: 60,
    );
  }
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await _revealNative(tester, finder);
  expect(finder.hitTestable(), findsOneWidget);
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _choose(WidgetTester tester, String key, String label) async {
  await _tap(tester, find.byKey(ValueKey(key)));
  await until(tester, () async => find.text(label).evaluate().isNotEmpty);
  await _tap(tester, find.text(label).last);
}

Future<void> _preview(WidgetTester tester, String name) => until(
  tester,
  () async =>
      find.byType(ImportReviewDialog).evaluate().isNotEmpty &&
      find.text(name).evaluate().isNotEmpty &&
      find
          .byKey(const ValueKey('import-review-confirm'))
          .evaluate()
          .any((e) => (e.widget as FilledButton).onPressed != null),
);

Future<File> _coverFixture(Directory root) async {
  final recorder = ui.PictureRecorder(), canvas = Canvas(recorder);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 900, 600),
    Paint()..color = const Color(0xff246bb3),
  );
  canvas.drawRect(
    const Rect.fromLTWH(450, 0, 450, 600),
    Paint()..color = const Color(0xffdc8243),
  );
  canvas.drawCircle(
    const Offset(650, 220),
    95,
    Paint()..color = const Color(0xfff3e7bd),
  );
  final picture = recorder.endRecording(),
      image = await picture.toImage(900, 600);
  try {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    return await File(p.join(root.path, 'fixtures', 'cover-source.png'))
        .writeAsBytes(png!.buffer.asUint8List());
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  ensureNativeWarmUpBinding();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets('native058 original-scope import/shelf/crop/reader completion', (
    tester,
  ) async {
    const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
    if (output.isEmpty) {
      throw StateError('Owned native output directory is required');
    }
    final parent = await Directory(output).create(recursive: true);
    final root = await parent.createTemp('v1-completion-v058-');
    final canonical = await root.resolveSymbolicLinks();
    if (!p.equals(p.normalize(root.absolute.path), p.normalize(canonical))) {
      throw StateError('Native fixture aliases are not supported');
    }
    if (!RegExp(
      r'^[CD]:[\\/]codex-toolchains[\\/](?:builds|authoring)[\\/]bandu-build-v058[^\\/]*[\\/]artifacts[\\/]integration[\\/]v1-completion-v058-[A-Za-z0-9_-]+$',
      caseSensitive: false,
    ).hasMatch(canonical)) {
      throw StateError('Native fixture must stay in the owned058 output tree');
    }
    await Directory(p.join(root.path, 'fixtures')).create();
    await Directory(p.join(root.path, 'screenshots')).create();
    final firstText =
        '第一章 河岸\n\n广告银狐沿河行走，旧地图仍在原处。\n\n${'旅人在桥边读信，没有跨越未读原文。\n\n' * 120}第二章 远方\n\n新的路仍需自己阅读。';
    final secondText =
        '第一章 独立小说\n\n广告这本书有自己的 API 与解析方式。\n\n${'每本书的设置独立保存。\n\n' * 30}';
    final firstFile = await File(p.join(root.path, 'fixtures', 'alpha.txt'))
        .writeAsString(firstText);
    final secondFile = await File(p.join(root.path, 'fixtures', 'beta.txt'))
        .writeAsString(secondText);
    final coverSource = await _coverFixture(root);
    final originalHashes = <String, String>{};
    for (final file in [firstFile, secondFile, coverSource]) {
      originalHashes[p
              .relative(file.path, from: root.path)
              .replaceAll(Platform.pathSeparator, '/')] =
          '${await sha256.bind(file.openRead()).first}';
    }
    final store = ReaderStore(File(p.join(root.path, 'reader.sqlite'))),
        capture = GlobalKey();
    final ai = AiRepository(store),
        shelf = ShelfRepository(store, root),
        response = _FixtureResponse();
    for (final id in ['native-a', 'native-b']) {
      await ai.saveProfile(
        ApiProfile(
          id: id,
          name: id == 'native-a' ? '本地模拟 A' : '本地模拟 B',
          baseUrl: 'https://example.invalid',
          model: 'mock-$id',
          isDefault: id == 'native-a',
          retries: 0,
        ),
      );
    }
    PlatformFile selected(String name, File file) => PlatformFile(
      name: name,
      path: file.path,
      size: file.lengthSync(),
      readStream: file.openRead(),
    );
    final picker = FixturePicker([
      selected('原生甲.txt', firstFile),
      selected('原生乙.txt', secondFile),
    ]);
    final previousPicker = FilePicker.platform;
    var factories = 0;
    int? alpha, beta;
    final captures = <String>[];
    Future<void> shot(String name) async {
      await tester.pump(const Duration(milliseconds: 350));
      await screenshot(capture, p.join(root.path, 'screenshots', name));
      captures.add(name);
    }

    Future<void> snapshot(String name) =>
        store.customStatement('VACUUM INTO ?', [p.join(root.path, name)]);
    tester.testTextInput.register();
    try {
      FilePicker.platform = picker;
      await tester.pumpWidget(
        RepaintBoundary(
          key: capture,
          child: BanduApp(
            store: store,
            library: Directory(p.join(root.path, 'originals')),
            container: root,
            vault: _FixtureVault(),
            requestFactory: () {
              factories++;
              return response;
            },
          ),
        ),
      );
      await until(tester, () async => find.text('导入').evaluate().isNotEmpty);
      await _tap(tester, find.text('导入'));
      await until(
        tester,
        () async => find
            .byKey(const ValueKey('import-batch-confirm'))
            .evaluate()
            .isNotEmpty,
      );
      await _choose(tester, 'import-api-profile', '本地模拟 A');
      await _choose(tester, 'import-analysis-mode', '暂不做 AI 解析');
      await _tap(tester, find.text('文字过滤（0 条）'));
      await tester.enterText(
        find.byKey(const ValueKey('import-filter-rules')),
        '广告',
      );
      await shot('01-batch-api-mode.png');
      expect(await store.books(), isEmpty);
      await _tap(tester, find.byKey(const ValueKey('import-batch-confirm')));
      await _preview(tester, '原生甲.txt');
      expect(await store.books(), isEmpty);
      expect(factories, 0);
      expect(
        tester
            .widget<SelectableText>(
              find.byKey(const ValueKey('import-body-preview')),
            )
            .data,
        isNot(contains('广告')),
      );
      await snapshot('precommit-first.sqlite');
      await tester.ensureVisible(
        find.byKey(const ValueKey('import-body-preview')),
      );
      await shot('02-first-precommit-preview.png');
      await _tap(tester, find.byKey(const ValueKey('import-review-confirm')));
      await _preview(tester, '原生乙.txt');
      alpha = (await store.books()).single.id;
      await _choose(tester, 'import-api-profile', '本地模拟 B');
      await _choose(tester, 'import-analysis-mode', '全文预解析：导入后先查看估算');
      await _tap(tester, find.byKey(const ValueKey('import-preview-refresh')));
      await _preview(tester, '原生乙.txt');
      expect((await store.books()).length, 1);
      expect((await store.analysisOptions(alpha)).mode, 'none');
      expect((await ai.settings(alpha)).profileId, 'native-a');
      await snapshot('precommit-second.sqlite');
      await tester.ensureVisible(
        find.byKey(const ValueKey('import-api-profile')),
      );
      await shot('03-per-book-api-mode.png');
      await _tap(tester, find.byKey(const ValueKey('import-review-confirm')));
      await until(tester, () async => find.text('导入结果').evaluate().isNotEmpty);
      expect(find.text('成功 2 / 2 本'), findsOneWidget);
      beta = (await store.books()).singleWhere((b) => b.id != alpha).id;
      expect((await ai.settings(beta)).profileId, 'native-b');
      expect((await store.analysisOptions(beta)).mode, 'full');
      expect(factories, 0);
      expect((await store.usageTotals()).attempts, 0);
      expect(await store.analysisJobs(alpha), isEmpty);
      expect(await store.analysisJobs(beta), isEmpty);
      await _tap(tester, find.widgetWithText(TextButton, '关闭'));
      await until(
        tester,
        () async => find
            .byKey(const ValueKey('shelf-view-toggle'))
            .evaluate()
            .isNotEmpty,
      );
      await _tap(tester, find.byKey(const ValueKey('shelf-view-toggle')));
      await _choose(tester, 'shelf-order', '最近阅读');
      await shot('04-shelf-list-sort.png');
      await _tap(tester, find.byKey(const ValueKey('shelf-batch-mode')));
      await _tap(tester, find.byKey(ValueKey('shelf-select-$alpha')));
      await _tap(tester, find.byKey(ValueKey('shelf-select-$beta')));
      await _tap(tester, find.byKey(const ValueKey('shelf-batch-apply')));
      await _tap(
        tester,
        find.byKey(const ValueKey('shelf-batch-group-enabled')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('shelf-batch-group')),
        '原生分组',
      );
      await tester.enterText(
        find.byKey(const ValueKey('shelf-batch-tags')),
        '回归',
      );
      await shot('05-batch-group-tags.png');
      await _tap(tester, find.byKey(const ValueKey('shelf-batch-confirm')));
      await until(
        tester,
        () async => (await shelf.byId(alpha!))!.group == '原生分组',
      );
      // Applying a batch already exits selection mode. Wait for the actual
      // management control instead of toggling selection back on.
      final manageAlpha = find.byWidgetPredicate(
        (widget) =>
            widget is PopupMenuButton<String> &&
            widget.tooltip == '管理《原生甲》' &&
            widget.enabled,
      );
      await until(tester, () async => manageAlpha.evaluate().isNotEmpty);
      await _tap(tester, manageAlpha);
      await _tap(tester, find.text('书名 / 分组 / 标签'));
      await until(
        tester,
        () async =>
            find.byKey(const ValueKey('book-author')).evaluate().isNotEmpty,
      );
      await tester.enterText(find.byKey(const ValueKey('book-title')), '原生改名');
      await tester.enterText(find.byKey(const ValueKey('book-author')), '原生作者');
      await _choose(tester, 'book-content-type', '报告');
      await shot('06-author-classification.png');
      await _tap(tester, find.text('保存书籍信息'));
      await until(
        tester,
        () async => (await shelf.byId(alpha!))!.author == '原生作者',
      );
      FilePicker.platform = FixturePicker([selected('合成封面.png', coverSource)]);
      await _tap(tester, find.byTooltip('管理《原生改名》'));
      await _tap(tester, find.text('上传封面'));
      await until(
        tester,
        () async => find
            .byKey(const ValueKey('cover-crop-canvas'))
            .evaluate()
            .isNotEmpty,
      );
      await _tap(tester, find.byKey(const ValueKey('cover-crop-zoom')));
      final canvas = find.byKey(const ValueKey('cover-crop-canvas'));
      await tester.ensureVisible(canvas);
      await tester.dragFrom(tester.getCenter(canvas), const Offset(65, 0));
      await shot('07-real-cover-crop.png');
      await _tap(tester, find.byKey(const ValueKey('cover-crop-confirm')));
      await until(
        tester,
        () async => (await shelf.byId(alpha!))!.cover.isNotEmpty,
      );
      await shot('08-saved-cover.png');
      await _tap(tester, find.byKey(ValueKey('shelf-open-$alpha')));
      await until(
        tester,
        () async => find.byType(ContinuousReader).evaluate().isNotEmpty,
      );
      await _tap(tester, find.byTooltip('阅读排版'));
      await _choose(tester, 'reading-palette', '夜间');
      await _tap(tester, find.byKey(const ValueKey('save-reading-options')));
      await until(
        tester,
        () async =>
            find.byType(ContinuousReader).evaluate().isNotEmpty &&
            (await shelf.reading(alpha!)).background == 0xff181c20,
      );
      expect(
        Theme.of(tester.element(find.byType(ContinuousReader)))
            .colorScheme
            .surface
            .toARGB32(),
        0xff181c20,
      );
      expect(
        Theme.of(
          tester.element(find.byKey(const ValueKey('reader-companion-panel'))),
        ).colorScheme.surface.toARGB32(),
        0xff181c20,
      );
      await shot('09-reader-coordinated-theme.png');
      await tester.pump(const Duration(seconds: 2));
      await _tap(tester, find.byKey(const ValueKey('explain-visible')));
      await until(
        tester,
        () async =>
            response.calls.length == 1 &&
            find
                .byWidgetPredicate(
                  (w) => w is AiMarkdown && w.data.contains('本地合成解释'),
                )
                .evaluate()
                .isNotEmpty,
      );
      await _tap(
        tester,
        find.byKey(const ValueKey('collapse-companion-panel')),
      );
      expect(response.cancelled, false);
      await shot('10-panel-collapsed-stream.png');
      response.complete();
      await until(
        tester,
        () async => (await ai.history(alpha!)).any(
          (row) =>
              row.status == 'complete' && row.content.contains('面板收起后流式回答仍然保留'),
        ),
      );
      await tester.drag(
        find.byKey(const ValueKey('toolbar-drag-handle')),
        const Offset(-120, -70),
      );
      await _tap(tester, find.byKey(const ValueKey('collapse-reader-toolbar')));
      await _tap(tester, find.byKey(const ValueKey('toggle-reading-chrome')));
      await shot('11-toolbar-edge-chrome.png');
      // A center-body tap restores chrome without recreating the reader.
      final body = find.byKey(const ValueKey('chapter-scroll'));
      final hiddenReader = tester.state(find.byType(ContinuousReader));
      await tester.tapAt(tester.getRect(body).center);
      await until(
        tester,
        () async =>
            find.byTooltip('返回书架').hitTestable().evaluate().isNotEmpty &&
            !(await shelf.experience(alpha!)).chromeHidden,
      );
      expect(tester.state(find.byType(ContinuousReader)), same(hiddenReader));
      await _tap(tester, find.byTooltip('返回书架'));
      await until(
        tester,
        () async =>
            find.byKey(ValueKey('shelf-open-$alpha')).evaluate().isNotEmpty,
      );
      await _tap(tester, find.byKey(ValueKey('shelf-open-$alpha')));
      await until(
        tester,
        () async =>
            find.byType(ContinuousReader).evaluate().isNotEmpty &&
            find
                .byKey(const ValueKey('expand-companion-panel'))
                .evaluate()
                .isNotEmpty,
      );
      expect((await shelf.experience(alpha)).panelExpanded, false);
      expect((await shelf.experience(alpha)).toolbarCollapsed, true);
      expect((await shelf.experience(alpha)).chromeHidden, false);
      // The center action restores hidden chrome; it does not hide visible
      // chrome. Explicitly hide it again for the persisted reopened snapshot.
      await _tap(tester, find.byKey(const ValueKey('toggle-reading-chrome')));
      await until(
        tester,
        () async => (await shelf.experience(alpha!)).chromeHidden,
      );
      expect((await shelf.experience(alpha)).chromeHidden, true);
      await shot('12-reopened-reader.png');
      expect(factories, 1);
      expect(response.calls.single['profile'], 'native-a');
      expect(response.calls.single['source'], isNot(contains('广告')));
      expect(response.finished, true);
      expect(captures, nativeV058Screenshots);
      expect(tester.takeException(), isNull);
      await snapshot('final-proof.sqlite');
      final fixture = {
        'scenario': 'completion-core',
        'syntheticOnly': true,
        'version': '0.58.0+58',
        'alphaId': alpha,
        'betaId': beta,
        'rawFileSha256': originalHashes,
        'expectedModes': {'alpha': 'none', 'beta': 'full'},
        'expectedProfiles': {'alpha': 'native-a', 'beta': 'native-b'},
        'expectedScreenshots': nativeV058Screenshots,
        'precommitDatabases': [
          'precommit-first.sqlite',
          'precommit-second.sqlite',
        ],
        'finalDatabase': 'final-proof.sqlite',
        'canonicalDatabase': 'reader.sqlite',
        'sourceNames': {'alpha': '原生甲.txt', 'beta': '原生乙.txt'},
        'sourceFixturePaths': {
          'alpha': 'fixtures/alpha.txt',
          'beta': 'fixtures/beta.txt',
        },
        'coverFixture': 'fixtures/cover-source.png',
        'expectedGroup': '原生分组',
        'expectedTag': '回归',
        'expectedAuthor': '原生作者',
        'expectedTitle': '原生改名',
        'integrationSourceSha256':
            '${await sha256.bind(File(p.join(Directory(output).parent.parent.path, 'integration_test', 'v1_completion_reader_test.dart')).openRead()).first}',
      };
      await File(p.join(root.path, 'fixture.json'))
          .writeAsString(const JsonEncoder.withIndent('  ').convert(fixture));
      await File(p.join(root.path, 'result.json')).writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'verified': true,
          'test': 'native058-v1-completion',
          'syntheticOnly': true,
          'requestFactories': factories,
          'mockCalls': response.calls,
          'realApiRequests': 0,
          'transport': 'in-test _FixtureResponse override; no HttpClient call',
          'screenshots': captures,
          'picker': 'synthetic file-picker stub; OS picker not tested',
          'physicalAndroidTested': false,
          'testWarmUpFramesWhilePumpWaits': true,
          'visualReview':
              'required separately; no visual claim from PNG existence',
        }),
      );
    } catch (error, stack) {
      await File(p.join(root.path, 'error.txt'))
          .writeAsString('$error\n$stack');
      try {
        await screenshot(capture, p.join(root.path, 'error.png'));
      } catch (_) {}
      rethrow;
    } finally {
      response.complete();
      FilePicker.platform = previousPicker;
      tester.testTextInput.unregister();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 350));
      await store.close();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
  testWidgets(
    'native058 imported Markdown source structures and bounded table selection',
    _markdownScenario,
    timeout: const Timeout(Duration(minutes: 4)),
  );
  testWidgets(
    'native058 selectively restored keyless book explicitly rebinds OS-encrypted API credential before a guarded request',
    _restoredApiScenario,
    timeout: const Timeout(Duration(minutes: 5)),
  );
  testWidgets(
    'native058 PDF source return and transient highlight retain original viewport, selection and saved marks',
    nativePdfNavigationScenario,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

Future<void> _markdownScenario(WidgetTester tester) async {
  const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
  if (output.isEmpty) throw StateError('Owned native output is required');
  final parent = await Directory(output).create(recursive: true);
  final root = await parent.createTemp('v1-completion-v058-markdown-');
  final canonical = await root.resolveSymbolicLinks();
  if (!p.equals(p.normalize(root.absolute.path), p.normalize(canonical)) ||
      !RegExp(
        r'^[CD]:[\\/]codex-toolchains[\\/](?:builds|authoring)[\\/]bandu-build-v058[^\\/]*[\\/]artifacts[\\/]integration[\\/]v1-completion-v058-markdown-[A-Za-z0-9_-]+$',
        caseSensitive: false,
      ).hasMatch(canonical)) {
    throw StateError('Native Markdown fixture must use its owned058 tree');
  }
  await Directory(p.join(root.path, 'fixtures')).create();
  await Directory(p.join(root.path, 'screenshots')).create();
  final sourceRoot = Directory(output).parent.parent.path;
  final source = await File(
    p.join(
      sourceRoot,
      'test',
      'fixtures',
      'markdown',
      'source-structures-v058.md',
    ),
  ).copy(p.join(root.path, 'fixtures', 'source.md'));
  final asset = await File(
    p.join(sourceRoot, 'test', 'fixtures', 'markdown', 'local-page.png'),
  ).copy(p.join(root.path, 'fixtures', 'local-page.png'));
  final text = await source.readAsString();
  final tableStart = text.indexOf('| 角色 |');
  final selectedStart = text.indexOf('银狐00🦊');
  const selectedText = '银狐00🦊';
  expect(tableStart, greaterThan(0));
  expect(selectedStart, greaterThan(tableStart));
  final hashes = <String, String>{};
  for (final file in [source, asset]) {
    hashes[p
            .relative(file.path, from: root.path)
            .replaceAll(Platform.pathSeparator, '/')] =
        '${await sha256.bind(file.openRead()).first}';
  }
  final store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
  final previousPicker = FilePicker.platform;
  final capture = GlobalKey();
  final shots = <String>[], observedWindows = <Map<String, Object?>>[];
  var factories = 0;
  Future<void> shot(String name) async {
    await tester.pump(const Duration(milliseconds: 350));
    await screenshot(capture, p.join(root.path, 'screenshots', name));
    shots.add(name);
  }

  Future<void> snapshot(String name) =>
      store.customStatement('VACUUM INTO ?', [p.join(root.path, name)]);
  List<SourceRange> visible() {
    final viewport = tester.getRect(
      find.byKey(const ValueKey('chapter-scroll')),
    );
    return [
      for (final element in find.byType(EpubSurface).evaluate())
        ...(tester.state<EpubSurfaceState>(find.byWidget(element.widget)))
            .visibleRanges(viewport),
    ];
  }

  void recordWindow(String name) {
    final table = tester.widget<Table>(
      find.byKey(ValueKey('markdown-source-table-$tableStart')),
    );
    final ranges = visible();
    expect(
      table.children.length,
      lessThanOrEqualTo(MarkdownSourceTable.maxRows),
    );
    expect(
      table.children.every(
        (r) => r.children.length <= MarkdownSourceTable.maxColumns,
      ),
      true,
    );
    final unseenRow = text.indexOf('银狐25🦊');
    expect(coversRange(ranges, SourceRange(unseenRow, unseenRow + 6)), false);
    observedWindows.add({
      'name': name,
      'mountedRows': table.children.length,
      'mountedColumns': table.children.first.children.length,
      'visibleRanges': [
        for (final range in ranges) [range.start, range.end],
      ],
    });
  }

  tester.testTextInput.register();
  try {
    FilePicker.platform = FixturePicker([
      PlatformFile(
        name: '结构原文.md',
        path: source.path,
        size: source.lengthSync(),
        readStream: source.openRead(),
      ),
    ]);
    await tester.pumpWidget(
      RepaintBoundary(
        key: capture,
        child: BanduApp(
          store: store,
          library: Directory(p.join(root.path, 'originals')),
          container: root,
          vault: _FixtureVault(),
          requestFactory: () {
            factories++;
            throw StateError(
              'Markdown reading must not create an API transport',
            );
          },
        ),
      ),
    );
    await until(tester, () async => find.text('导入').evaluate().isNotEmpty);
    await _tap(tester, find.text('导入'));
    await _preview(tester, '结构原文.md');
    await _choose(tester, 'import-analysis-mode', '暂不做 AI 解析');
    await _tap(tester, find.byKey(const ValueKey('import-preview-refresh')));
    await _preview(tester, '结构原文.md');
    expect(await store.books(), isEmpty);
    expect(factories, 0);
    await snapshot('precommit-first.sqlite');
    await shot('01-markdown-precommit.png');
    await _tap(tester, find.byKey(const ValueKey('import-review-confirm')));
    // A single successful import opens its reader directly. The summary route
    // exists only for a batch; its absence must not strand this native case.
    await until(
      tester,
      () async =>
          find.byType(ImportReviewDialog).evaluate().isEmpty &&
          find.byType(ContinuousReader).evaluate().isNotEmpty &&
          (await store.books()).length == 1,
    );
    final book = (await store.books()).single;
    expect(book.state, 'ready');
    expect((await store.analysisOptions(book.id)).mode, 'none');
    final tableKey = find.byKey(ValueKey('markdown-source-table-$tableStart'));
    await until(tester, () async => tableKey.evaluate().isNotEmpty);
    await tester.ensureVisible(tableKey);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MarkdownSourceTable), findsOneWidget);
    recordWindow('initial');
    final hiddenColumn = text.indexOf('未显示列00');
    expect(
      coversRange(visible(), SourceRange(hiddenColumn, hiddenColumn + 7)),
      false,
    );
    // Select an actual rendered cell with the native mouse gesture pipeline.
    final paragraphFinder = find.byWidgetPredicate(
      (widget) =>
          widget is RichText &&
          widget.text.toPlainText().replaceAll('\u200b', '') == selectedText,
    );
    expect(paragraphFinder, findsOneWidget);
    await tester.ensureVisible(paragraphFinder);
    await tester.pump(const Duration(milliseconds: 250));
    final paragraph = tester.renderObject<RenderParagraph>(paragraphFinder);
    Offset point(int offset) =>
        paragraph.localToGlobal(
          paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero),
        ) +
        const Offset(0, 12);
    final gesture = await tester.startGesture(
      point(0),
      kind: ui.PointerDeviceKind.mouse,
    );
    await gesture.moveTo(point(selectedText.length));
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.up();
    await until(tester, () async => find.text('保存划线').evaluate().isNotEmpty);
    await _tap(tester, find.text('保存划线'));
    await until(tester, () async => (await store.quotes(book.id)).isNotEmpty);
    final quote = (await store.quotes(book.id)).single;
    expect(quote.start, selectedStart);
    expect(quote.end, selectedStart + selectedText.length);
    expect(quote.text, selectedText);
    await tester.ensureVisible(tableKey);
    await shot('02-markdown-structures.png');
    await _tap(
      tester,
      find.byKey(ValueKey('markdown-table-next-row-$tableStart')),
    );
    await _tap(
      tester,
      find.byKey(ValueKey('markdown-table-next-column-$tableStart')),
    );
    recordWindow('next-row-and-column');
    expect(
      coversRange(
        visible(),
        SourceRange(selectedStart, selectedStart + selectedText.length),
      ),
      false,
    );
    await shot('03-markdown-page-window.png');
    expect(factories, 0);
    expect((await store.usageTotals()).attempts, 0);
    expect(await store.analysisJobs(book.id), isEmpty);
    expect(shots, nativeV058MarkdownScreenshots);
    expect(tester.takeException(), isNull);
    await snapshot('final-proof.sqlite');
    await File(p.join(root.path, 'fixture.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'scenario': 'markdown-source',
        'syntheticOnly': true,
        'version': '0.58.0+58',
        'bookId': book.id,
        'rawFileSha256': hashes,
        'sourceFixture': 'fixtures/source.md',
        'assetFixture': 'fixtures/local-page.png',
        'sourceName': '结构原文.md',
        'tableStart': tableStart,
        'selectedText': selectedText,
        'selectedStart': selectedStart,
        'selectedEnd': selectedStart + selectedText.length,
        'expectedScreenshots': nativeV058MarkdownScreenshots,
        'integrationSourceSha256':
            '${await sha256.bind(File(p.join(sourceRoot, 'integration_test', 'v1_completion_reader_test.dart')).openRead()).first}',
      }),
    );
    await File(p.join(root.path, 'result.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'verified': true,
        'scenario': 'markdown-source',
        'syntheticOnly': true,
        'requestFactories': factories,
        'realApiRequests': 0,
        'testWarmUpFramesWhilePumpWaits': true,
        'screenshots': shots,
        'tableWindows': observedWindows,
        'picker': 'synthetic file-picker stub; OS picker not tested',
        'visualReview':
            'required separately; no visual claim from PNG existence',
      }),
    );
  } catch (error, stack) {
    await File(p.join(root.path, 'error.txt')).writeAsString('$error\n$stack');
    try {
      await screenshot(capture, p.join(root.path, 'error.png'));
    } catch (_) {}
    rethrow;
  } finally {
    FilePicker.platform = previousPicker;
    tester.testTextInput.unregister();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 350));
    await store.close();
  }
}

class _RestoredApiResponse extends ChatRequest {
  _RestoredApiResponse(this.calls);
  final List<Map<String, Object?>> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    expect(key, 'synthetic-new-restored-key');
    calls.add({
      'profile': profile.id,
      'model': profile.model,
      'messages': messages,
    });
    yield const ChatEvent(text: '恢复后手动请求成功。', usage: 19, finish: 'stop');
  }
}

Future<void> _restoredApiScenario(WidgetTester tester) async {
  const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
  if (output.isEmpty) throw StateError('Owned native output is required');
  final parent = await Directory(output).create(recursive: true);
  final root = await parent.createTemp('v1-completion-v058-restored-api-');
  final canonical = await root.resolveSymbolicLinks();
  if (!p.equals(p.normalize(root.absolute.path), p.normalize(canonical)) ||
      !RegExp(
        r'^[CD]:[\\/]codex-toolchains[\\/](?:builds|authoring)[\\/]bandu-build-v058[^\\/]*[\\/]artifacts[\\/]integration[\\/]v1-completion-v058-restored-api-[A-Za-z0-9_-]+$',
        caseSensitive: false,
      ).hasMatch(canonical)) {
    throw StateError('Native restored API fixture must use its owned058 tree');
  }
  await Directory(p.join(root.path, 'fixtures')).create();
  await Directory(p.join(root.path, 'screenshots')).create();
  final incomingRoot = await Directory(p.join(root.path, 'incoming')).create();
  final localRoot = await Directory(p.join(root.path, 'local')).create();
  const body = '第一章 石桥\n银狐在桥边等候旅人。\n林舟拿着地图走近石桥。';
  final fixtureSource = await File(p.join(root.path, 'fixtures', 'source.txt'))
      .writeAsString(body);
  final original = File(p.join(incomingRoot.path, 'originals', 'source.txt'));
  await original.parent.create();
  await fixtureSource.copy(original.path);
  final incoming = ReaderStore(
    File(p.join(incomingRoot.path, 'reader.sqlite')),
  );
  final local = ReaderStore(File(p.join(localRoot.path, 'reader.sqlite')));
  ReaderStore? restored;
  var incomingClosed = false, localClosed = false;
  final capture = GlobalKey(), shots = <String>[];
  final calls = <Map<String, Object?>>[];
  var factories = 0;
  Future<void> shot(String name) async {
    await tester.pump(const Duration(milliseconds: 350));
    await screenshot(capture, p.join(root.path, 'screenshots', name));
    shots.add(name);
  }

  Future<void> snapshot(String name) =>
      restored!.customStatement('VACUUM INTO ?', [p.join(root.path, name)]);
  tester.testTextInput.register();
  try {
    const sourceProfile = ApiProfile(
      id: 'same',
      name: '恢复接口',
      baseUrl: 'https://example.invalid/v1',
      model: 'restored-model',
      isDefault: true,
      retries: 0,
    );
    final sourceAi = AiRepository(incoming);
    var book = await incoming.addBook('恢复后的银狐', original.path);
    await incoming.addBlocks(book, [const TextBlock(0, 0, body)]);
    await incoming.setState(book, 'ready');
    await incoming.saveOriginalFingerprint(
      book,
      'source.txt',
      'txt',
      SourceFingerprint(
        (await sha256.bind(original.openRead()).first).toString(),
        await original.length(),
      ),
    );
    await sourceAi.saveProfile(sourceProfile);
    await sourceAi.saveSettings(
      book,
      const CompanionSettings(profileId: 'same', recall: false),
    );
    final interrupted = await sourceAi.create(
      await incoming.selection(book, 0, 6),
      sourceProfile,
      const CompanionSettings(profileId: 'same', recall: false),
    );
    await sourceAi.save(
      interrupted.update(content: '中断前的输出仍保留', status: 'running'),
    );
    await AiRepository(local).saveProfile(
      const ApiProfile(
        id: 'same',
        name: '本机保留配置',
        baseUrl: 'https://local.invalid/v1',
        model: 'local-model',
        isDefault: true,
      ),
    );
    final localVault = SystemKeyVault(
      Directory(p.join(localRoot.path, 'secrets')),
    );
    await localVault.write('same', 'synthetic-local-collision-key');
    final archive = await LibraryBackup(
      incoming,
      incomingRoot,
      incomingRoot,
    ).create(Directory(p.join(incomingRoot.path, 'export')));
    final preview = await LibraryBackup(
      local,
      localRoot,
      localRoot,
    ).inspect(archive);
    expect(preview.includesCredentials, false);
    final service = SelectiveRestore(local, localRoot, localRoot);
    final family = (await incoming.bookVersion(book)).familyId;
    final review = await service.review(preview, [
      RestoreDecision(familyId: family, action: RestoreAction.copy),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await service.prepare(preview, review);
    await service.activate(merged, review);
    final active = await activeLibrary(localRoot);
    expect(active.path, merged.directory);
    await incoming.close();
    incomingClosed = true;
    await local.close();
    localClosed = true;
    restored = ReaderStore(File(p.join(active.path, 'reader.sqlite')));
    final ai = AiRepository(restored);
    book = (await restored.books()).single.id;
    final restoredProfile = (await ai.settings(book)).profileId!;
    expect(restoredProfile, isNot('same'));
    final vault = SystemKeyVault(Directory(p.join(active.path, 'secrets')));
    expect(await vault.read(restoredProfile), isNull);
    expect(await vault.read('same'), 'synthetic-local-collision-key');
    expect((await ai.history(book)).single.status, 'paused');
    await tester.pumpWidget(
      RepaintBoundary(
        key: capture,
        child: BanduApp(
          store: restored,
          library: Directory(p.join(active.path, 'originals')),
          container: localRoot,
          vault: vault,
          requestFactory: () {
            factories++;
            return _RestoredApiResponse(calls);
          },
        ),
      ),
    );
    await until(tester, () async => find.text('恢复后的银狐').evaluate().isNotEmpty);
    await _tap(tester, find.text('恢复后的银狐'));
    await until(
      tester,
      () async => find.byType(ContinuousReader).evaluate().isNotEmpty,
    );
    await tester.pump(const Duration(seconds: 3));
    expect(factories, 0);
    expect(calls, isEmpty);
    expect((await restored.usageTotals()).attempts, 0);
    await shot('01-restored-keyless-reader.png');
    await _tap(tester, find.byKey(const ValueKey('explain-visible')));
    await until(
      tester,
      () async => find.textContaining('请在 API 池填写此接口的密钥').evaluate().isNotEmpty,
    );
    expect(calls, isEmpty);
    expect((await restored.usageTotals()).attempts, 0);
    expect((await ai.history(book)), hasLength(1));
    await snapshot('prebind-proof.sqlite');
    await shot('02-explicit-keyless-refused.png');

    await _tap(tester, find.byTooltip('更多'));
    await _tap(tester, find.text('API 池'));
    await until(
      tester,
      () async => find.byType(ApiPoolPage).evaluate().isNotEmpty,
    );
    await _tap(tester, find.text('恢复接口'));
    await until(tester, () async => find.text('编辑接口').evaluate().isNotEmpty);
    final secret = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.obscureText,
    );
    await _revealNative(tester, secret);
    await tester.enterText(secret, 'synthetic-new-restored-key');
    FocusManager.instance.primaryFocus?.unfocus();
    await shot('03-restored-api-edit.png');
    await _tap(tester, find.text('保存接口'));
    await until(tester, () async => find.text('编辑接口').evaluate().isEmpty);
    final savedProfile = (await ai.profiles()).singleWhere(
      (profile) => profile.id == restoredProfile,
    );
    expect(savedProfile.credentialRef, isNotNull);
    expect(savedProfile.credentialStorageId, savedProfile.credentialRef);
    expect(savedProfile.credentialStorageId, isNot(restoredProfile));
    expect(
      await vault.read(savedProfile.credentialStorageId),
      'synthetic-new-restored-key',
    );
    expect(await vault.read(restoredProfile), isNull);
    expect(await vault.read('same'), 'synthetic-local-collision-key');
    await tester.pageBack();
    await until(
      tester,
      () async => find.byType(ContinuousReader).evaluate().isNotEmpty,
    );
    await _tap(tester, find.byTooltip('本书伴读设置'));
    await until(
      tester,
      () async => find.byType(CompanionSettingsPage).evaluate().isNotEmpty,
    );
    final profileField = find.byWidgetPredicate(
      (widget) =>
          widget is DropdownButtonFormField<String> &&
          widget.decoration.labelText == '本书 API',
    );
    await _tap(tester, profileField);
    await _tap(tester, find.text('恢复接口 · restored-model').last);
    await shot('04-restored-book-bind.png');
    await _tap(tester, find.text('保存本书设置'));
    await until(
      tester,
      () async => find.byType(CompanionSettingsPage).evaluate().isEmpty,
    );
    expect((await ai.settings(book)).profileId, restoredProfile);
    expect(calls, isEmpty);
    expect((await restored.usageTotals()).attempts, 0);
    await snapshot('postbind-proof.sqlite');
    await _tap(tester, find.byKey(const ValueKey('explain-visible')));
    await until(
      tester,
      () async =>
          calls.length == 1 &&
          (await ai.history(book)).any(
            (row) => row.status == 'complete' && row.content == '恢复后手动请求成功。',
          ),
    );
    expect(calls.single['profile'], restoredProfile);
    expect(jsonEncode(calls.single['messages']), contains('银狐在桥边等候旅人'));
    expect((await restored.usageTotals()).attempts, 1);
    final history = await ai.history(book);
    expect(history, hasLength(2));
    expect(
      history.where((row) => row.content == '中断前的输出仍保留').single.status,
      'paused',
    );
    await shot('05-restored-explicit-response.png');
    await snapshot('final-proof.sqlite');
    expect(tester.takeException(), isNull);
    expect(shots, nativeV058RestoredApiScreenshots);
    await File(p.join(root.path, 'fixture.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'scenario': 'restored-api',
        'syntheticOnly': true,
        'version': '0.58.0+58',
        'bookId': book,
        'profileId': restoredProfile,
        'activeLibrary': p
            .relative(active.path, from: root.path)
            .replaceAll(Platform.pathSeparator, '/'),
        'sourceFixture': 'fixtures/source.txt',
        'sourceName': 'source.txt',
        'rawFileSha256': {
          'fixtures/source.txt':
              (await sha256.bind(fixtureSource.openRead()).first).toString(),
        },
        'expectedScreenshots': nativeV058RestoredApiScreenshots,
        'integrationSourceSha256':
            (await sha256
                    .bind(
                      File(
                        p.join(
                          Directory(output).parent.parent.path,
                          'integration_test',
                          'v1_completion_reader_test.dart',
                        ),
                      ).openRead(),
                    )
                    .first)
                .toString(),
      }),
    );
    await File(p.join(root.path, 'result.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'scenario': 'restored-api',
        'syntheticOnly': true,
        'verified': true,
        'screenshots': shots,
        'realApiRequests': 0,
        'mockCalls': calls,
        'requestFactories': factories,
        'newRequestsDuringRestoreAndBinding': 0,
        'credentialStorage': 'Native SystemKeyVault OS encrypt/decrypt; only synthetic credentials. No plaintext/ciphertext/revisions recorded.',
        'importedProfileInitiallyKeyless': true,
        'collidingLocalCredentialPreserved': true,
        'sameProcessAppStoreReopenedThroughActiveLibrary': true,
        'secondOperatingSystemProcessLaunchTested': false,
        'testWarmUpFramesWhilePumpWaits': true,
        'physicalAndroidTested': false,
        'visualReview':
            'Required separately; PNG presence is not visual acceptance',
      }),
    );
  } catch (error, stack) {
    await File(p.join(root.path, 'error.txt')).writeAsString('$error\n$stack');
    try {
      await screenshot(capture, p.join(root.path, 'error.png'));
    } catch (_) {}
    rethrow;
  } finally {
    tester.testTextInput.unregister();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 350));
    await restored?.close();
    if (!incomingClosed) await incoming.close();
    if (!localClosed) await local.close();
  }
}
