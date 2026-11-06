import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/shelf_view_preferences.dart';
import 'package:bandu_reader/ui/shelf_view.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show settleDatabase;

Future<ShelfViewSettings> _readSavedPreferences(
  WidgetTester tester,
  Directory root,
) async {
  var done = false;
  ShelfViewSettings? value;
  Object? failure;
  StackTrace? stack;
  // A queued UI save can still need the widget test clock. Keep pumping that
  // clock while the actual file read, ordered after those saves, uses real IO.
  unawaited(
    ShelfViewPreferences(root).load().then<void>(
      (settings) {
        value = settings;
        done = true;
      },
      onError: (Object error, StackTrace trace) {
        failure = error;
        stack = trace;
        done = true;
      },
    ),
  );
  await waitForRealUi(
    tester,
    () => done,
    timeout: const Duration(seconds: 15),
    reason: 'The actual queued preference file read did not finish',
  );
  if (failure != null) {
    Error.throwWithStackTrace(failure!, stack!);
  }
  return value!;
}

Future<void> _show(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    final scroll = find
        .descendant(
          of: find.byKey(const ValueKey('shelf-scroll')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      finder,
      260,
      scrollable: scroll,
      maxScrolls: 50,
    );
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

void main() {
  for (final size in [const Size(393, 852), const Size(852, 393)]) {
    testWidgets(
      'grid/list, author category filters and remembered recent sort fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu058-shelf-ui-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final shelf = ShelfRepository(store, root);
        final ids = await tester.runAsync(() async {
          final a = await store.addBook('甲书', 'a.txt'),
              b = await store.addBook('乙书', 'b.md');
          await store.setState(a, 'ready');
          await store.setState(b, 'ready');
          await shelf.edit(
            a,
            title: '甲书',
            group: '',
            tags: [],
            author: '作者甲',
            contentType: 'novel',
          );
          await shelf.edit(
            b,
            title: '乙书',
            group: '',
            tags: [],
            author: '作者乙',
            contentType: 'report',
          );
          await shelf.touchRead(a, atMillis: 100);
          await shelf.touchRead(b, atMillis: 200);
          return [a, b];
        });
        Widget app() => MaterialApp(
          home: Scaffold(
            body: ShelfView(
              repository: shelf,
              onOpen: (_) async {},
              canMutate: () => true,
            ),
          ),
        );
        await tester.pumpWidget(app());
        await waitForRealUi(
          tester,
          () =>
              find.byType(LinearProgressIndicator).evaluate().isEmpty &&
              find.text('共 2 本').evaluate().isNotEmpty,
        );
        await _show(tester, find.byKey(const ValueKey('shelf-view-toggle')));
        await tester.tap(find.byKey(const ValueKey('shelf-view-toggle')));
        await tester.pumpAndSettle();
        await _show(tester, find.byKey(ValueKey('shelf-open-${ids!.first}')));
        expect(find.text('作者甲'), findsOneWidget);
        await _show(tester, find.byKey(const ValueKey('shelf-order')));
        await tester.tap(find.byKey(const ValueKey('shelf-order')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('最近阅读').last);
        await settleDatabase(tester);
        await _show(tester, find.byKey(ValueKey('shelf-open-${ids.last}')));
        await _show(tester, find.byKey(ValueKey('shelf-open-${ids.first}')));
        expect(
          tester.getTopLeft(find.byKey(ValueKey('shelf-open-${ids.last}'))).dy,
          lessThan(
            tester
                .getTopLeft(find.byKey(ValueKey('shelf-open-${ids.first}')))
                .dy,
          ),
        );
        await _show(tester, find.byKey(const ValueKey('shelf-type')));
        await tester.tap(find.byKey(const ValueKey('shelf-type')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('报告').last);
        await settleDatabase(tester);
        expect(find.text('共 1 本'), findsOneWidget);
        final saved = await _readSavedPreferences(tester, root);
        expect(
          saved.list,
          true,
          reason: 'The actual queued preference file writes must finish before simulating restart',
        );
        expect(saved.order, ShelfOrder.recent);
        expect(saved.contentType, 'report');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pumpWidget(app());
        await settleDatabase(tester);
        expect(
          tester
              .widget<DropdownButton<String>>(
                find.byKey(const ValueKey('shelf-type')),
              )
              .value,
          'report',
        );
        expect(
          tester
              .widget<DropdownButton<ShelfOrder>>(
                find.byKey(const ValueKey('shelf-order')),
              )
              .value,
          ShelfOrder.recent,
        );
        expect(find.byTooltip('切换为封面视图'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await store.close();
          await root.delete(recursive: true);
        });
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }

  testWidgets(
    'selection crosses pages, cancellation keeps data and explicit batch apply adds tags only to selected books',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bandu058-batch-ui-'),
          ))!,
          store = ReaderStore.forTest(NativeDatabase.memory());
      final shelf = ShelfRepository(store, root);
      await tester.runAsync(() async {
        for (var i = 1; i <= 30; i++) {
          final id = await store.addBook('书$i', 'source$i.txt');
          await store.setState(id, 'ready');
          await shelf.edit(id, title: '书$i', group: '原组', tags: ['原标签']);
        }
      });
      var busy = false, allowed = true;
      final events = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ShelfView(
              repository: shelf,
              onOpen: (_) async {},
              canMutate: () => allowed && !busy,
              canContinueMutating: () => allowed,
              onBusy: (value) {
                busy = value;
                events.add(value);
              },
            ),
          ),
        ),
      );
      await settleDatabase(tester);
      await _show(tester, find.byKey(const ValueKey('shelf-batch-mode')));
      await tester.tap(find.byKey(const ValueKey('shelf-batch-mode')));
      await tester.pump();
      await tester.tap(find.text('选择本页'));
      await tester.pump();
      expect(find.text('已选 24 本（跨页保留）'), findsOneWidget);
      await _show(tester, find.text('下一页'));
      await tester.tap(find.text('下一页'));
      await settleDatabase(tester);
      await _show(tester, find.byKey(const ValueKey('shelf-select-6')));
      await tester.tap(find.byKey(const ValueKey('shelf-select-6')));
      await tester.pump();
      expect(find.text('已选 25 本（跨页保留）'), findsOneWidget);
      await _show(tester, find.byKey(const ValueKey('shelf-batch-apply')));
      await tester.tap(find.byKey(const ValueKey('shelf-batch-apply')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('shelf-batch-group-enabled')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('shelf-batch-group')),
        '新组',
      );
      await tester.enterText(
        find.byKey(const ValueKey('shelf-batch-tags')),
        '新标签',
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect((await shelf.byId(30))!.group, '原组');
      await tester.tap(find.byKey(const ValueKey('shelf-batch-apply')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('shelf-batch-group-enabled')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('shelf-batch-group')),
        '新组',
      );
      await tester.enterText(
        find.byKey(const ValueKey('shelf-batch-tags')),
        '新标签',
      );
      await tester.tap(find.byKey(const ValueKey('shelf-batch-confirm')));
      await settleDatabase(tester);
      for (final id in [6, 7, 30]) {
        expect((await shelf.byId(id))!.group, '新组');
        expect((await shelf.byId(id))!.tags, ['原标签', '新标签']);
      }
      expect((await shelf.byId(5))!.group, '原组');
      expect((await shelf.byId(5))!.tags, ['原标签']);
      expect(events, [true, false]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await store.close();
        await root.delete(recursive: true);
      });
    },
  );

  testWidgets(
    'author/category editing and late activity guard preserve original identity',
    (tester) async {
      final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bandu058-edit-ui-'),
          ))!,
          store = ReaderStore.forTest(NativeDatabase.memory());
      final shelf = ShelfRepository(store, root),
          id = await store.addBook('原书名', 'original.txt');
      final initial = (await shelf.byId(id))!;
      var permitted = true;
      final busy = <bool>[];
      Widget app() => MaterialApp(
        home: BookEditPage(
          repository: shelf,
          initial: initial,
          canMutate: () => true,
          canContinueMutating: () => permitted,
          onBusy: (value) {
            busy.add(value);
            if (value) permitted = false;
          },
        ),
      );
      await tester.pumpWidget(app());
      await tester.enterText(find.byKey(const ValueKey('book-author')), '新作者');
      await tester.ensureVisible(
        find.byKey(const ValueKey('book-content-type')),
      );
      await tester.tap(find.byKey(const ValueKey('book-content-type')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('报告').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保存书籍信息'));
      await tester.tap(find.text('保存书籍信息'));
      await settleDatabase(tester);
      expect((await shelf.byId(id))!.author, '');
      expect((await shelf.byId(id))!.contentType, 'novel');
      expect((await shelf.byId(id))!.book.path, 'original.txt');
      expect(find.textContaining('书库状态已变化'), findsOneWidget);
      expect(busy, [true, false]);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await store.close();
        await root.delete(recursive: true);
      });
    },
  );

  testWidgets(
    'author and classification save through the actual shelf editor without changing source identity',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu058-author-ui-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          shelf = ShelfRepository(store, root);
      final id = await store.addBook('原书', 'original-file.txt');
      await store.setState(id, 'ready');
      var busy = false;
      final events = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ShelfView(
              repository: shelf,
              onOpen: (_) async {},
              canMutate: () => !busy,
              canContinueMutating: () => true,
              onBusy: (value) {
                busy = value;
                events.add(value);
              },
            ),
          ),
        ),
      );
      await settleDatabase(tester);
      await _show(tester, find.byTooltip('管理《原书》'));
      await tester.tap(find.byTooltip('管理《原书》'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('书名 / 分组 / 标签'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('book-title')), '更新书名');
      await tester.enterText(
        find.byKey(const ValueKey('book-author')),
        '读者指定作者',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('book-content-type')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('book-content-type')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('报告').last);
      await tester.pumpAndSettle();
      final save = find.text('保存书籍信息');
      await tester.scrollUntilVisible(
        save,
        140,
        scrollable: find
            .descendant(
              of: find.byType(BookEditPage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await waitForRealUi(
        tester,
        () => find.byType(BookEditPage).evaluate().isEmpty,
      );
      final saved = (await shelf.byId(id))!;
      expect(saved.book.id, id);
      expect(saved.book.path, 'original-file.txt');
      expect(saved.book.title, '更新书名');
      expect(saved.author, '读者指定作者');
      expect(saved.contentType, 'report');
      expect((await shelf.page(query: '指定作者')).books.single.book.id, id);
      expect((await shelf.page(contentType: 'novel')).total, 0);
      expect(events, [true, false]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await store.close();
        await root.delete(recursive: true);
      });
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );
  testWidgets(
    'manual group drag order is committed once with mutation guard and existing names preserved',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          shelf = ShelfRepository(store, Directory.systemTemp);
      for (final name in ['甲组', '乙组', '丙组']) {
        await shelf.saveGroup(name);
      }
      var busy = false;
      final events = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: ShelfGroupsPage(
            repository: shelf,
            canMutate: () => !busy,
            canContinueMutating: () => true,
            onBusy: (value) {
              busy = value;
              events.add(value);
            },
          ),
        ),
      );
      await settleDatabase(tester);
      final first = find.byKey(const ValueKey('shelf-group-甲组')),
          last = find.byKey(const ValueKey('shelf-group-丙组'));
      final gesture = await tester.startGesture(tester.getCenter(first));
      await tester.pump(const Duration(milliseconds: 650));
      await gesture.moveTo(
        Offset(tester.getCenter(last).dx, tester.getBottomLeft(last).dy + 40),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await gesture.up();
      await settleDatabase(tester);
      expect(await shelf.groups(), ['乙组', '丙组', '甲组']);
      expect(events, [true, false]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
    variant: const TargetPlatformVariant({TargetPlatform.android}),
  );
}
