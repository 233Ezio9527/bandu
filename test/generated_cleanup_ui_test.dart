import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/generated_cleanup_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

const _profile = ApiProfile(
  id: 'offline-cleanup-ui',
  name: '离线测试',
  baseUrl: 'https://example.invalid',
  model: 'synthetic',
);

class _Fixture {
  _Fixture(this.store, this.book, this.ids, this.otherId, this.ideaId);
  final ReaderStore store;
  final int book, otherId, ideaId;
  final List<int> ids;
  AiRepository get ai => AiRepository(store);
}

Future<_Fixture> _seed(int count) async {
  final store = ReaderStore.forTest(NativeDatabase.memory());
  final ai = AiRepository(store);
  final notes = IdeaRepository(store);
  await ai.saveProfile(_profile);
  final book = await store.addBook('合成书名', '/synthetic-cleanup-ui.txt');
  final other = await store.addBook('另一书', '/synthetic-other-ui.txt');
  for (final id in [book, other]) {
    await store.addBlocks(id, [const TextBlock(0, 0, '银狐守桥。')]);
    await store.setState(id, 'ready');
  }
  final ids = <int>[];
  for (var i = 0; i < count; i++) {
    final row = (await ai.create(
      await store.selection(book, 0, 4),
      _profile,
      const CompanionSettings(),
    )).update(content: '不可在清理界面显示的未来情节 $i', status: 'complete');
    await ai.save(row);
    ids.add(row.id);
  }
  final kept = (await ai.create(
    await store.selection(other, 0, 4),
    _profile,
    const CompanionSettings(),
  )).update(content: '另一书的解释保留', status: 'complete');
  await ai.save(kept);
  final note = await notes.add(
    book,
    '自己的猜想保留',
    [],
    explanationId: ids.last,
    excerpt: '自己的已保存摘录',
  );
  return _Fixture(store, book, ids, kept.id, note.id);
}

Future<void> _open(
  WidgetTester tester,
  _Fixture fixture, {
  TargetPlatform platform = TargetPlatform.windows,
  void Function(bool?)? onClosed,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(platform: platform),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              final result = await Navigator.push<bool>(
                context,
                MaterialPageRoute(
                  builder: (_) => GeneratedCleanupScreen(
                    store: fixture.store,
                    bookId: fixture.book,
                  ),
                ),
              );
              onClosed?.call(result);
            },
            child: const Text('打开清理'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开清理'));
  await waitForRealUi(
    tester,
    () =>
        find
            .byKey(ValueKey('generated-row-explanation:${fixture.ids.last}'))
            .evaluate()
            .isNotEmpty &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty,
  );
}

Future<void> _selectLatestAndReview(
  WidgetTester tester,
  _Fixture fixture,
) async {
  final row = find.byKey(
    ValueKey('generated-row-explanation:${fixture.ids.last}'),
  );
  await revealControl(tester, row);
  await tester.tap(row);
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('generated-cleanup-review')));
  await waitForRealUi(
    tester,
    () =>
        tester
                .widget<FilledButton>(
                  find.byKey(const ValueKey('generated-cleanup-commit')),
                )
                .onPressed !=
            null &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty,
  );
  await revealControl(tester, find.text('本批清理影响'));
}

void main() {
  final layouts = <(TargetPlatform, Size)>[
    (TargetPlatform.android, const Size(393, 852)),
    (TargetPlatform.android, const Size(852, 393)),
    (TargetPlatform.android, const Size(800, 1280)),
    (TargetPlatform.windows, const Size(1280, 800)),
  ];
  for (final layout in layouts) {
    testWidgets(
      'cleanup is metadata-only and confirmation is cancellable at $layout',
      (tester) async {
        await tester.binding.setSurfaceSize(layout.$2);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final fixture = (await tester.runAsync(() => _seed(2)))!;
        try {
          await _open(tester, fixture, platform: layout.$1);
          expect(find.textContaining('不可在清理界面显示的未来情节'), findsNothing);
          final before = (await tester.runAsync(
            () => fixture.ai.byId(fixture.ids.last),
          ))!;
          await _selectLatestAndReview(tester, fixture);
          final preview = tester
              .widget<Text>(
                find.byKey(const ValueKey('generated-cleanup-preview')),
              )
              .data!;
          expect(preview, contains('个人点子：1 条'));
          expect(preview, contains('数据库文件通常不会立即缩小'));
          expect(preview, isNot(contains(before.content)));
          expect(
            (await tester.runAsync(() => fixture.ai.byId(before.id)))!.content,
            before.content,
          );
          await tester.tap(
            find.byKey(const ValueKey('generated-cleanup-commit')),
          );
          await tester.pumpAndSettle();
          expect(find.text('确认清理所选生成内容？'), findsOneWidget);
          await tester.tap(find.text('返回检查'));
          await tester.pumpAndSettle();
          expect(
            (await tester.runAsync(() => fixture.ai.byId(before.id)))!.content,
            before.content,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await tester.runAsync(fixture.store.close);
        }
      },
      variant: TargetPlatformVariant.only(layout.$1),
    );
  }

  testWidgets(
    'stale review refuses commit, fresh confirmed cleanup pops and preserves personal records',
    (tester) async {
      final fixture = (await tester.runAsync(() => _seed(3)))!;
      bool? result;
      try {
        await _open(tester, fixture, onClosed: (value) => result = value);
        await _selectLatestAndReview(tester, fixture);
        final original = (await tester.runAsync(
          () => fixture.ai.byId(fixture.ids.last),
        ))!;
        await tester.runAsync(
          () => fixture.ai.save(original.update(content: '预览后发生的修改')),
        );
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-commit')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-confirm')),
        );
        await waitForRealUi(
          tester,
          () =>
              find
                  .byKey(const ValueKey('generated-cleanup-message'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('generated-cleanup-message')),
              )
              .data,
          contains('本批清理未提交'),
        );
        expect(
          (await tester.runAsync(() => fixture.ai.byId(original.id)))!.content,
          '预览后发生的修改',
        );
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-review')),
        );
        await waitForRealUi(
          tester,
          () =>
              find
                  .byKey(const ValueKey('generated-cleanup-preview'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-commit')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-confirm')),
        );
        await waitForRealUi(
          tester,
          () => result == true && find.text('打开清理').evaluate().isNotEmpty,
        );
        expect(
          (await tester.runAsync(() => fixture.ai.byId(original.id)))!.content,
          '',
        );
        expect(
          await tester.runAsync(
            () => fixture.store.generatedRemoved('explanation', original.id),
          ),
          true,
        );
        expect(
          (await tester.runAsync(() => fixture.ai.byId(fixture.ids.first)))!
              .content,
          contains('未来情节'),
        );
        expect(
          (await tester.runAsync(() => fixture.ai.byId(fixture.otherId)))!
              .content,
          '另一书的解释保留',
        );
        final note = await tester.runAsync(
          () => fixture.store
              .customSelect(
                'SELECT body,excerpt FROM ideas WHERE id=${fixture.ideaId}',
              )
              .getSingle(),
        );
        expect(note!.read<String>('body'), '自己的猜想保留');
        expect(note.read<String>('excerpt'), '自己的已保存摘录');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(fixture.store.close);
      }
    },
  );

  testWidgets(
    'backgrounding invalidates even an open confirmation and requires a new review',
    (tester) async {
      final fixture = (await tester.runAsync(() => _seed(1)))!;
      try {
        await _open(tester, fixture);
        await _selectLatestAndReview(tester, fixture);
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-commit')),
        );
        await tester.pumpAndSettle();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-confirm')),
        );
        await tester.pumpAndSettle();
        expect(
          (await tester.runAsync(() => fixture.ai.byId(fixture.ids.last)))!
              .content,
          contains('未来情节'),
        );
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('generated-cleanup-commit')),
              )
              .onPressed,
          isNull,
        );
        expect(
          find.byKey(const ValueKey('generated-cleanup-preview')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(fixture.store.close);
      }
    },
  );

  testWidgets(
    'keyset pages show at most twenty records and retain choices across categories',
    (tester) async {
      final fixture = (await tester.runAsync(() => _seed(21)))!;
      try {
        await _open(tester, fixture);
        await revealControl(
          tester,
          find.byKey(ValueKey('generated-row-explanation:${fixture.ids.last}')),
        );
        await tester.tap(
          find.byKey(ValueKey('generated-row-explanation:${fixture.ids.last}')),
        );
        await tester.pump();
        await revealControl(tester, find.byTooltip('下一页生成记录'));
        await tester.tap(find.byTooltip('下一页生成记录'));
        await waitForRealUi(
          tester,
          () =>
              find.text('第 2 页 · 每页最多 20 项').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(
          find.byKey(
            ValueKey('generated-row-explanation:${fixture.ids.first}'),
          ),
          findsOneWidget,
        );
        expect(find.text('已选 1 / 200 项'), findsOneWidget);
        await revealControl(
          tester,
          find.byKey(const ValueKey('generated-kind-idea_run')),
          delta: -200,
        );
        await tester.tap(find.byKey(const ValueKey('generated-kind-idea_run')));
        await waitForRealUi(
          tester,
          () =>
              find.text('此类别暂无生成记录。').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(find.text('已选 1 / 200 项'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(fixture.store.close);
      }
    },
  );
}
