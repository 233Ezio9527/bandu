import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/reader_palette.dart';
import 'package:bandu_reader/ui/reader_system_ui.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ControlledRequest;
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('publication palette keeps original theme; explicit night colors link controls', () {
    final original = ThemeData(colorSchemeSeed: Colors.green);
    final publication = ReaderPalette.resolve(const ReadingOptions(), original);
    expect(identical(publication.theme, original), true);
    const options = ReadingOptions(
      foreground: 0xffe6e1d4,
      background: 0xff171b20,
    );
    final night = ReaderPalette.resolve(options, original);
    expect(night.theme.brightness, Brightness.dark);
    expect(night.theme.colorScheme.onSurface, const Color(0xffe6e1d4));
    expect(night.chrome, const Color(0xff171b20));
    expect(night.panel, Color.lerp(night.chrome, const Color(0xffe6e1d4), .05));
    expect(night.systemStyle.statusBarIconBrightness, Brightness.light);
    expect(
      night.systemStyle.systemNavigationBarIconBrightness,
      Brightness.light,
    );
  });

  testWidgets(
    'native bars serialize requests and restore after an in-flight hide',
    (tester) async {
      const channel = MethodChannel('dev.bandu/reader-system-ui');
      final calls = <bool>[];
      final methods = <String>[];
      final first = Completer<void>();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        methods.add(call.method);
        calls.add(call.arguments as bool);
        if (calls.length == 1) await first.future;
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final ui = ReaderSystemUi();
      ui.update(
        android: true,
        immersive: true,
        style: SystemUiOverlayStyle.light,
      );
      await waitForRealUi(tester, () => calls.isNotEmpty);
      expect(calls, [true]);
      final restored = ui.restore();
      first.complete();
      await waitForRealUi(tester, () => calls.length == 2);
      await restored;
      expect(calls, [true, false]);
      expect(methods, everyElement('setImmersive'));
      ui.update(
        android: true,
        immersive: false,
        style: SystemUiOverlayStyle.dark,
      );
      await tester.pump();
      expect(calls, [true, false]);
      ui.update(
        android: false,
        immersive: true,
        style: SystemUiOverlayStyle.light,
      );
      await tester.pump();
      expect(calls, [true, false]);
    },
  );

  for (final mode in ['scroll', 'paged']) {
    testWidgets(
      'center tap restores $mode chrome and leaves an active source selection alone',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final id = await store.addBook('中间点击', '/synthetic.txt');
        const text = '银狐与旅人沿着河岸寻找地图。这段正文用于验证选文仍然保持。';
        await store.addBlocks(id, [const TextBlock(0, 0, text)]);
        var centers = 0;
        final selections = <SourceSelection>[];
        final errors = <String>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ContinuousReader(
                store: store,
                bookId: id,
                chapter: const ChapterEntry('正文', '', 0, text.length),
                firstOrdinal: 0,
                lastOrdinal: 0,
                targetOrdinal: 0,
                targetOffset: 0,
                fontSize: 20,
                experience: ReaderExperience(
                  readingMode: mode,
                  chromeHidden: true,
                ),
                onCenterTap: () => centers++,
                onSelection: selections.add,
                onPosition: (_) {},
                onError: errors.add,
              ),
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => tester
              .renderObjectList<RenderParagraph>(find.byType(RichText))
              .any((p) => p.text.toPlainText().startsWith('银狐')),
        );
        final viewport = tester.getRect(
          find.byKey(const ValueKey('chapter-scroll')),
        );
        await tester.tapAt(viewport.center);
        await tester.pump();
        expect(centers, 1);
        final paragraph = tester
            .renderObjectList<RenderParagraph>(find.byType(RichText))
            .firstWhere((p) => p.text.toPlainText().startsWith('银狐'));
        Offset point(int offset) => paragraph.localToGlobal(
          paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
              const Offset(0, 10),
        );
        final gesture = await tester.startGesture(
          point(1),
          kind: PointerDeviceKind.mouse,
        );
        await gesture.moveTo(point(12));
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.up();
        await waitForRealUi(tester, () => selections.isNotEmpty);
        final selected = selections.last;
        await tester.tapAt(viewport.center);
        await tester.pump();
        expect(
          centers,
          1,
          reason: 'Center restoration must not consume a selected source',
        );
        expect(selections.last.start, selected.start);
        expect(selections.last.end, selected.end);
        expect(errors, isEmpty);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      },
    );
  }

  testWidgets(
    'collapsing a live companion preserves its stream, response state, and per-book choices on reopen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final root = (await tester.runAsync(
        () =>
            Directory('D:/codex-toolchains/temp/bandu')
                .createTemp('reader-controls-v058-'),
      ))!;
      final id = await store.addBook('继续伴读', '/synthetic.txt');
      await store.addBlocks(id, [TextBlock(0, 0, '银狐沿着河岸寻找朋友留下的地图。\n' * 100)]);
      await store.setState(id, 'ready');
      final ai = AiRepository(store), shelf = ShelfRepository(store, root);
      const profile = ApiProfile(
        id: 'test',
        name: '测试',
        baseUrl: 'https://example.com',
        model: 'test',
        isDefault: true,
      );
      await ai.saveProfile(profile);
      await ai.saveSettings(id, const CompanionSettings(profileId: 'test'));
      final vault = MemoryVault();
      await vault.write('test', 'synthetic-key');
      final request = ControlledRequest();
      var requests = 0;
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            vault: vault,
            requestFactory: () {
              requests++;
              return request;
            },
          ),
        );
        await settleDatabase(tester);
        await tester.tap(find.text('继续伴读'));
        await waitForRealUi(
          tester,
          () =>
              find.byType(ContinuousReader).evaluate().isNotEmpty &&
              find
                  .byKey(const ValueKey('explain-visible'))
                  .hitTestable()
                  .evaluate()
                  .isNotEmpty,
        );
        await settleDatabase(tester);
        final reader = tester.state(find.byType(ContinuousReader));
        final panel = tester.element(
          find.byKey(const ValueKey('reader-companion-panel')),
        );
        await tester.tap(find.byKey(const ValueKey('explain-visible')));
        await waitForRealUi(tester, () => request.events.hasListener);
        request.events.add(const ChatEvent(text: '第一段正在生成。'));
        await waitForRealUi(
          tester,
          () => find.textContaining('第一段正在生成').evaluate().isNotEmpty,
        );
        await tester.tap(
          find.byKey(const ValueKey('collapse-companion-panel')),
        );
        await tester.pump();
        expect(request.cancelled, false);
        expect(
          find.byKey(const ValueKey('expand-companion-panel')).hitTestable(),
          findsOneWidget,
        );
        request.events.add(const ChatEvent(text: '面板收起后仍然继续。'));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('expand-companion-panel')));
        await waitForRealUi(
          tester,
          () => find.textContaining('面板收起后仍然继续').evaluate().isNotEmpty,
        );
        expect(
          identical(
            panel,
            tester.element(
              find.byKey(const ValueKey('reader-companion-panel')),
            ),
          ),
          true,
        );
        expect(
          identical(reader, tester.state(find.byType(ContinuousReader))),
          true,
        );
        expect(request.cancelled, false);
        expect(requests, 1);
        request.events.add(const ChatEvent(finish: 'stop'));
        await request.events.close();
        await settleDatabase(tester);
        await tester.tap(find.byKey(const ValueKey('collapse-reader-toolbar')));
        await tester.tap(
          find.byKey(const ValueKey('collapse-companion-panel')),
        );
        await settleDatabase(tester);
        final saved = await shelf.experience(id);
        expect(saved.panelExpanded, false);
        expect(saved.toolbarCollapsed, true);
        expect(saved.toolbarX, anyOf(0.0, 1.0));
        expect(
          find.byKey(const ValueKey('explain-visible')).hitTestable(),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('book-ideas')).hitTestable(),
          findsOneWidget,
        );
        await tester.tap(find.byTooltip('返回书架'));
        await settleDatabase(tester);
        await tester.tap(find.text('继续伴读'));
        await waitForRealUi(
          tester,
          () => find
              .byKey(const ValueKey('expand-companion-panel'))
              .hitTestable()
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const ValueKey('expand-reader-toolbar')).hitTestable(),
          findsOneWidget,
        );
        expect(requests, 1);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'night reading and Android bars follow center restore, route, lifecycle, shelf and disposal',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const native = MethodChannel('dev.bandu/reader-system-ui');
      final bars = <bool>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(native, (
        call,
      ) async {
        bars.add(call.arguments as bool);
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          native,
          null,
        ),
      );
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final root = (await tester.runAsync(
        () =>
            Directory('D:/codex-toolchains/temp/bandu')
                .createTemp('reader-bars-v058-'),
      ))!;
      final id = await store.addBook('夜间正文', '/synthetic.txt');
      await store.addBlocks(id, [TextBlock(0, 0, '银狐与旅人继续前行。\n' * 100)]);
      await store.setState(id, 'ready');
      final shelf = ShelfRepository(store, root);
      await shelf.saveReading(
        id,
        const ReadingOptions(foreground: 0xffeeeeee, background: 0xff171b20),
      );
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${root.path}/originals'),
            vault: MemoryVault(),
          ),
        );
        await settleDatabase(tester);
        await tester.tap(find.text('夜间正文'));
        await waitForRealUi(
          tester,
          () => find.byType(ContinuousReader).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        final appbar = tester.widget<AppBar>(find.byType(AppBar));
        expect(appbar.backgroundColor, const Color(0xff171b20));
        expect(
          appbar.systemOverlayStyle!.statusBarIconBrightness,
          Brightness.light,
        );
        final panel = tester.widget<Material>(
          find.byKey(const ValueKey('reader-companion-panel')),
        );
        expect(
          Theme.of(
            tester.element(
              find.byKey(const ValueKey('reader-companion-panel')),
            ),
          ).brightness,
          Brightness.dark,
        );
        expect(
          panel.color,
          Color.lerp(const Color(0xff171b20), const Color(0xffeeeeee), .05),
        );
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await tester.pumpAndSettle();
        expect(bars.last, true);
        await tester.tapAt(
          tester.getRect(find.byKey(const ValueKey('chapter-scroll'))).center,
        );
        await tester.pumpAndSettle();
        expect(bars.last, false);
        expect(find.byTooltip('章节目录').hitTestable(), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await tester.pumpAndSettle();
        expect(bars.last, true);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(bars.last, false);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(bars.last, true);
        final navigator = Navigator.of(
          tester.element(find.byType(ContinuousReader)),
        );
        unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('覆盖阅读页')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(bars.last, false);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(bars.last, true);
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('返回书架'));
        await settleDatabase(tester);
        expect(bars.last, false);
        await tester.tap(find.text('夜间正文'));
        await waitForRealUi(
          tester,
          () => find.byType(ContinuousReader).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await tester.pumpAndSettle();
        expect(bars.last, true);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(bars.last, false);
        expect((await store.usageTotals()).attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
    variant: TargetPlatformVariant({TargetPlatform.android}),
  );
}
