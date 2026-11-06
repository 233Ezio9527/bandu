import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/reading_marks_page.dart';
import 'package:bandu_reader/ui/reader_workspace.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/reveal_control.dart';
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

const _profile = ApiProfile(
  id: 'mark-explanation-fixture',
  name: '离线标记解释',
  baseUrl: 'https://example.invalid',
  model: 'fixture',
  isDefault: true,
  retries: 0,
);

class _Vault implements KeyVault {
  int reads = 0;
  Completer<void>? _entered;
  Completer<String?>? _release;

  void hold() {
    _entered = Completer<void>();
    _release = Completer<String?>();
  }

  bool get waiting => _entered?.isCompleted == true;

  void release() {
    final pending = _release;
    if (pending != null && !pending.isCompleted) {
      pending.complete('offline-fixture-key');
    }
  }

  @override
  Future<String?> read(String id) {
    reads++;
    final pending = _release;
    if (pending != null && !pending.isCompleted) {
      if (!_entered!.isCompleted) _entered!.complete();
      return pending.future;
    }
    return Future.value('offline-fixture-key');
  }

  @override
  Future<void> write(String id, String value) async {}

  @override
  Future<void> delete(String id) async {}
}

class _CapturedRequest extends ChatRequest {
  _CapturedRequest(this.app);

  final _App app;

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expect(beforeDispatch, isNotNull);
    await beforeDispatch!();
    if (cancelled) return;
    app.guardedDispatches++;
    app.calls.add([for (final message in messages) Map.of(message)]);
    yield const ChatEvent(text: '标记原文的离线解释。', usage: 11, finish: 'stop');
  }
}

class _App {
  _App(this.store, this.book, this.body, this.vault);

  final ReaderStore store;
  final int book;
  final String body;
  final _Vault vault;
  final calls = <List<Map<String, String>>>[];
  int guardedDispatches = 0;
  bool _closed = false;

  AiRepository get repository => AiRepository(store);

  Future<void> close(WidgetTester tester) async {
    if (_closed) return;
    _closed = true;
    vault.release();
    await settleDatabase(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await closeTestStore(tester, store);
  }
}

Future<_App> _open(WidgetTester tester, {required bool strict}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final store = ReaderStore.forTest(NativeDatabase.memory());
  final body = List.generate(
    80,
    (i) => '第$i段银狐守在石桥边，${'河岸的风吹过树梢' * 28}等待归来的旅人。\n\n',
  ).join();
  final book = await store.addBook('标记解释真实入口', '/synthetic-marks.txt');
  await store.addBlocks(book, [TextBlock(0, 0, body)]);
  await store.setState(book, 'ready');
  final repository = AiRepository(store);
  await repository.saveProfile(_profile);
  await repository.saveSettings(
    book,
    CompanionSettings(profileId: _profile.id, strict: strict, recall: false),
  );
  final app = _App(store, book, body, _Vault());
  addTearDown(() => app.close(tester));
  await tester.pumpWidget(
    BanduApp(
      store: store,
      library: Directory.systemTemp,
      vault: app.vault,
      requestFactory: () => _CapturedRequest(app),
    ),
  );
  await settleDatabase(tester);
  await tester.ensureVisible(find.text('标记解释真实入口'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('标记解释真实入口'));
  for (
    var i = 0;
    i < 20 && find.byType(ContinuousReader).evaluate().isEmpty;
    i++
  ) {
    await settleDatabase(tester);
  }
  expect(find.byType(ContinuousReader), findsOneWidget);
  await tester.pump(const Duration(seconds: 3));
  await settleDatabase(tester);
  expect(app.calls, isEmpty);
  return app;
}

Future<void> _menu(WidgetTester tester, String label) async {
  await tester.tap(find.byTooltip('更多'));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(label));
  await tester.pumpAndSettle();
  expect(find.text(label).hitTestable(), findsOneWidget);
  await tester.tap(find.text(label));
  await settleDatabase(tester);
}

Future<ReadingMark> _saveBookmark(WidgetTester tester, _App app) async {
  await _menu(tester, '添加书签');
  expect(find.text('书签内容'), findsOneWidget);
  final fields = find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(TextField),
  );
  await tester.enterText(fields.first, '通过实际界面保存的书签');
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(FilledButton, '保存'));
  await settleDatabase(tester);
  final marks = await app.store.readingMarks(app.book);
  expect(marks, hasLength(1));
  expect(marks.single.kind, 'bookmark');
  expect(marks.single.label, '通过实际界面保存的书签');
  expect(app.calls, isEmpty, reason: 'saving a bookmark never requests AI');
  return marks.single;
}

Future<void> _openMarks(WidgetTester tester) async {
  await _menu(tester, '书签、划线与笔记');
  expect(find.byType(ReadingMarksPage), findsOneWidget);
}

Finder _explain(ReadingMark mark) =>
    find.byKey(ValueKey(('explain-reading-mark', mark.id)));

Future<void> _tapExplain(WidgetTester tester, ReadingMark mark) async {
  final button = _explain(mark);
  await revealControl(tester, button);
  expect(tester.widget<TextButton>(button).onPressed, isNotNull);
  await tester.tap(button);
  await tester.pump();
}

class _ReaderSnapshot {
  _ReaderSnapshot(
    this.state,
    this.controller,
    this.pixels,
    this.visible,
    this.reading,
    this.viewport,
    this.anchorOffset,
    this.anchorInset,
    this.bannerHeight,
    this.workspace,
  );

  final Object state;
  final ScrollController controller;
  final double pixels;
  final List<SourceRange> visible;
  final ReadingState reading;
  final Rect viewport;
  final int? anchorOffset;
  final double? anchorInset;
  final double bannerHeight;
  final Rect workspace;
}

Future<_ReaderSnapshot> _readerSnapshot(WidgetTester tester, _App app) async {
  final reader = find.byType(ContinuousReader);
  final scroll = tester.widget<CustomScrollView>(
    find.byKey(const ValueKey('chapter-scroll')),
  );
  final viewport = tester.getRect(find.byKey(const ValueKey('chapter-scroll')));
  SourceAnchor? anchor;
  for (final element in find.byType(EpubSurface).evaluate()) {
    final surface = find.byWidget(element.widget);
    if (tester.getRect(surface).overlaps(viewport)) {
      anchor = tester
          .state<EpubSurfaceState>(surface)
          .anchorAt(viewport.top + 1);
      if (anchor != null) break;
    }
  }
  return _ReaderSnapshot(
    tester.state(reader),
    scroll.controller!,
    scroll.controller!.offset,
    mergeRanges([
      for (final element in find.byType(EpubSurface).evaluate())
        ...tester
            .state<EpubSurfaceState>(find.byWidget(element.widget))
            .visibleRanges(
              tester.getRect(find.byKey(const ValueKey('chapter-scroll'))),
            ),
    ]),
    await app.store.readingState(app.book),
    viewport,
    anchor?.offset,
    anchor == null ? null : anchor.globalY - viewport.top,
    find.byType(MaterialBanner).evaluate().isEmpty
        ? 0
        : tester.getRect(find.byType(MaterialBanner).first).height,
    tester.getRect(find.byType(ReaderWorkspace)),
  );
}

Future<void> _expectReaderUnmoved(
  WidgetTester tester,
  _App app,
  _ReaderSnapshot before, {
  bool allowRejectionBanner = false,
}) async {
  final after = await _readerSnapshot(tester, app);
  expect(identical(after.state, before.state), true);
  expect(identical(after.controller, before.controller), true);
  expect(after.pixels, closeTo(before.pixels, 1));
  expect(before.visible, isNotEmpty);
  expect(after.visible, isNotEmpty);
  expect(before.anchorOffset, isNotNull);
  expect(
    after.anchorOffset,
    before.anchorOffset,
    reason: 'actual original anchor at the top of the viewport does not move',
  );
  expect(after.anchorInset, closeTo(before.anchorInset!, 1));
  if (allowRejectionBanner) {
    debugPrint(
      'Rejected mark viewport: before=${before.viewport}, after=${after.viewport}, banner=${before.bannerHeight}->${after.bannerHeight}; source=${before.visible.first.start}:${before.visible.last.end}->${after.visible.first.start}:${after.visible.last.end}',
    );
    expect(after.bannerHeight, greaterThan(before.bannerHeight));
    expect(after.viewport.width, before.viewport.width);
    final bannerDelta = after.bannerHeight - before.bannerHeight;
    expect(
      after.workspace.height,
      closeTo(before.workspace.height - bannerDelta, 1),
      reason:
          'the rejection banner consumes the outer reading workspace height',
    );
    expect(after.viewport.top - before.viewport.top, closeTo(bannerDelta, 1));
    // The vertically split reader shares lost height with its companion panel.
    // Its top original anchor remains fixed relative to its own viewport.
    expect(
      before.viewport.height - after.viewport.height,
      inExclusiveRange(0, bannerDelta + 1),
    );
    expect(after.visible.first.start, before.visible.first.start);
    expect(after.visible.last.end, lessThanOrEqualTo(before.visible.last.end));
  } else {
    expect(
      [
        for (final range in after.visible) [range.start, range.end],
      ],
      [
        for (final range in before.visible) [range.start, range.end],
      ],
      reason: 'same-size rendered viewport retains identical original ranges',
    );
  }
  expect(after.reading.offset, before.reading.offset);
  expect(after.reading.fontSize, before.reading.fontSize);
  expect(after.reading.chapterOrdinal, before.reading.chapterOrdinal);
}

Future<void> _expectNoAi(_App app) async {
  expect(app.calls, isEmpty);
  expect(app.guardedDispatches, 0);
  expect((await app.store.usageTotals()).attempts, 0);
  expect(await app.repository.history(app.book), isEmpty);
  for (final table in ['analysis_jobs', 'reports']) {
    expect(
      (await app.store
              .customSelect('SELECT COUNT(*) n FROM $table')
              .getSingle())
          .read<int>('n'),
      0,
      reason: table,
    );
  }
}

Future<void> _waitForKey(WidgetTester tester, _Vault vault) async {
  for (var i = 0; i < 150 && !vault.waiting; i++) {
    await tester.pump(const Duration(milliseconds: 40));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  expect(
    vault.waiting,
    true,
    reason: 'the actual app request must reach the held key read',
  );
}

void main() {
  for (final strict in [false, true]) {
    testWidgets(
      'saved bookmark explicitly explains exact source without moving the reader or replacing history with strict=$strict',
      (tester) async {
        final app = await _open(tester, strict: strict);
        final mark = await _saveBookmark(tester, app);
        expect(mark.source.text.endsWith('。'), false);
        expect(mark.source.end, lessThan(app.body.indexOf('。') + 1));
        final old = await app.repository.create(
          mark.source,
          _profile,
          await app.repository.settings(app.book),
        );
        await app.repository.save(
          old.update(content: '旧解释必须保留', status: 'complete'),
        );
        await tester.drag(
          find.byKey(const ValueKey('chapter-scroll')),
          const Offset(0, -900),
        );
        await tester.pump(const Duration(seconds: 3));
        await settleDatabase(tester);
        final before = await _readerSnapshot(tester, app);
        expect(before.reading.offset, greaterThan(mark.source.end));

        await _openMarks(tester);
        await _tapExplain(tester, mark);
        await settleDatabase(tester);
        expect(find.byType(ReadingMarksPage), findsNothing);
        expect(app.calls, hasLength(1));
        expect(app.guardedDispatches, 1);
        final sent = jsonDecode(app.calls.single.last['content']!) as Map;
        expect(sent['选文'], mark.source.text);
        expect(
          sent['来源'],
          '书籍 ${app.book} [${mark.source.start}, ${mark.source.end})',
        );
        final history = await app.repository.history(app.book);
        expect(history, hasLength(2));
        final current = history.first;
        expect(current.id, isNot(old.id));
        expect(current.parentId, isNull);
        expect(current.status, 'complete');
        expect(current.source.start, mark.source.start);
        expect(current.source.end, mark.source.end);
        expect(current.source.text, mark.source.text);
        expect(current.content, '标记原文的离线解释。');
        expect((await app.repository.byId(old.id))!.content, '旧解释必须保留');
        expect((await app.repository.byId(old.id))!.status, 'complete');
        expect((await app.store.readingMarks(app.book)).single.id, mark.id);
        expect((await app.store.usageTotals()).attempts, 1);
        await _expectReaderUnmoved(tester, app, before);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'actively revealing an unread mark keeps explanation disabled and grants no read scope',
    (tester) async {
      final app = await _open(tester, strict: true);
      final start = app.body.length - 70, end = app.body.length - 20;
      final source = await app.store.selection(app.book, start, end);
      final id = await app.store.addReadingMark(
        source,
        kind: 'note',
        label: '未读标记名称机密',
        note: '未读标记附注机密',
      );
      final mark = (await app.store.readingMarks(app.book)).single;
      expect(mark.id, id);
      final before = await _readerSnapshot(tester, app);
      expect(await app.store.readRanges(app.book, start, end), isEmpty);
      await _openMarks(tester);
      expect(find.text('未读标记名称机密'), findsNothing);
      expect(find.text('未读标记附注机密'), findsNothing);
      await revealControl(tester, find.text('主动查看这条阅读标记'));
      await tester.tap(find.text('主动查看这条阅读标记'));
      await settleDatabase(tester);
      expect(find.text('未读标记名称机密'), findsOneWidget);
      expect(find.text('未读标记附注机密'), findsOneWidget);
      await revealControl(tester, _explain(mark));
      expect(tester.widget<TextButton>(_explain(mark)).onPressed, isNull);
      expect(await app.store.readRanges(app.book, start, end), isEmpty);
      expect(app.vault.reads, 0);
      await _expectNoAi(app);
      await tester.pageBack();
      await settleDatabase(tester);
      await _expectReaderUnmoved(tester, app, before);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a fully filtered UI-saved bookmark cannot explain or start usage',
    (tester) async {
      final app = await _open(tester, strict: false);
      final mark = await _saveBookmark(tester, app);
      await app.store.saveTextFilters(app.book, [
        TextFilterRule(mark.source.text, ignoreWhitespace: false),
      ]);
      await _openMarks(tester);
      expect(find.text('原文已被本书过滤规则隐藏'), findsOneWidget);
      await revealControl(tester, _explain(mark));
      expect(tester.widget<TextButton>(_explain(mark)).onPressed, isNull);
      expect(app.vault.reads, 0);
      await _expectNoAi(app);
      expect(tester.takeException(), isNull);
    },
  );

  for (final change in ['filter', 'strict']) {
    testWidgets(
      '$change change while the actual bookmark explanation waits for its key prevents dispatch and usage',
      (tester) async {
        final app = await _open(tester, strict: false);
        final mark = await _saveBookmark(tester, app);
        final before = await _readerSnapshot(tester, app);
        await _openMarks(tester);
        app.vault.hold();
        await _tapExplain(tester, mark);
        await _waitForKey(tester, app.vault);
        await waitForRealUi(
          tester,
          () => find.byType(ReadingMarksPage).evaluate().isEmpty,
        );
        expect(find.byType(ReadingMarksPage), findsNothing);
        expect(app.vault.reads, 1);
        if (change == 'filter') {
          await app.store.saveTextFilters(app.book, [
            TextFilterRule(mark.source.text, ignoreWhitespace: false),
          ]);
        } else {
          await app.repository.saveSettings(
            app.book,
            CompanionSettings(
              profileId: _profile.id,
              strict: true,
              recall: false,
            ),
          );
        }
        app.vault.release();
        await settleDatabase(tester);
        await _expectNoAi(app);
        await _expectReaderUnmoved(
          tester,
          app,
          before,
          allowRejectionBanner: true,
        );
        expect((await app.store.readingMarks(app.book)).single.id, mark.id);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
