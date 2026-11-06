import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/idea_editor.dart';
import 'package:bandu_reader/ui/idea_library.dart';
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
    'native idea management retains old text, discussion and source',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('ideas-v031-'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          original = File('${root.path}/originals/book.txt');
      const text = '第一章 河边\n\n旅人发现一幅旧地图，银狐等待他的回答。';
      await original.parent.create(recursive: true);
      await original.writeAsString(text);
      final hash = (await sha256.bind(original.openRead()).first).toString();
      tester.testTextInput.register();
      try {
        final book = await store.addBook('原生灵感样本', original.path);
        await store.addBlocks(book, [const TextBlock(0, 0, text)]);
        await store.addChapters(book, [
          const ChapterEntry('河边', '', 0, text.length),
        ]);
        await store.setState(book, 'ready');
        final repository = IdeaRepository(store),
            note = await IdeaRepository(store)
                .add(book, '银狐也许知道地图的来历', ['动物'], title: '最初的地图猜想');
        final run = await repository.createRun(
          bookId: book,
          ideaId: note.id,
          kind: 'discussion',
          question: '本地模拟讨论',
          snapshot: jsonEncode({
            'ids': [note.id],
            'notes': [note.snapshot()],
          }),
          settings: '{}',
          model: 'synthetic',
        );
        await repository.output(
          run.id,
          '这只是本地测试的旧讨论，保留最初的猜想。',
          'complete',
          '',
          null,
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: original.parent,
              container: root,
              vault: MemoryVault(),
              requestFactory: () =>
                  throw StateError('Offline native fixture must not call API'),
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$book')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$book')));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('跨书灵感总览'));
        await until(
          tester,
          () async => find.text('最初的地图猜想').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        Future<void> menu(String action) async {
          await tester.tap(find.byTooltip('管理点子'));
          await tester.pumpAndSettle();
          await tester.tap(find.text(action).last);
          await tester.pumpAndSettle();
        }

        Future<void> filter(String label) async {
          await tester.tap(find.byTooltip('筛选点子'));
          await tester.pumpAndSettle();
          await tester.tap(
            find.widgetWithText(CheckedPopupMenuItem<String>, label),
          );
          await tester.pumpAndSettle();
        }

        await menu('收藏');
        await filter('仅收藏');
        await until(
          tester,
          () async => find.text('最初的地图猜想').evaluate().isNotEmpty,
        );
        await menu('编辑点子');
        await until(
          tester,
          () async => find.byType(IdeaEditorPage).evaluate().isNotEmpty,
        );
        await tester.enterText(
          find.byKey(const ValueKey('edit-idea-title')),
          '更新后的地图猜想',
        );
        await tester.enterText(
          find.byKey(const ValueKey('edit-idea-body')),
          '现在我认为银狐可能只是传递地图的人。',
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('保存修改'),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('保存修改'));
        await until(
          tester,
          () async =>
              find.byType(IdeaEditorPage).evaluate().isEmpty &&
              find.text('更新后的地图猜想').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/edited-overview.png');
        await tester.tap(find.text('更新后的地图猜想'));
        await until(
          tester,
          () async => find.byType(IdeaHistoryPage).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(find.text('点子已修改 · 此讨论保留生成时的旧快照。'), findsOneWidget);
        await tester.ensureVisible(find.text('点子已修改 · 此讨论保留生成时的旧快照。'));
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/old-discussion-retained.png');
        await tester.pageBack();
        await tester.pumpAndSettle();
        await menu('删除点子');
        await tester.tap(find.widgetWithText(FilledButton, '删除'));
        await until(
          tester,
          () async => find.text('更新后的地图猜想').evaluate().isEmpty,
        );
        await filter('已删除');
        await until(
          tester,
          () async => find.text('更新后的地图猜想').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/recoverable-deletion.png');
        await tester.tap(find.text('更新后的地图猜想'));
        await until(
          tester,
          () async => find.byType(IdeaHistoryPage).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (w) => w is IconButton && w.tooltip == '发送点子追问',
                ),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (w) => w is IconButton && w.tooltip == '编辑点子',
                ),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, '从原始点子开始讨论'))
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<TextButton>(
                find.widgetWithText(TextButton, '重新生成 · 保留此版本'),
              )
              .onPressed,
          isNull,
        );
        await tester.pageBack();
        await tester.pumpAndSettle();
        await menu('恢复点子');
        await filter('全部点子');
        await until(
          tester,
          () async => find.text('更新后的地图猜想').evaluate().isNotEmpty,
        );
        final current = (await repository.byId(note.id))!,
            revisions = await repository.revisions(note.id),
            savedRun = (await repository.run(run.id))!;
        expect(current.favorite, true);
        expect(current.deleted, false);
        expect(revisions.single['body'], note.body);
        expect(savedRun.snapshot, run.snapshot);
        expect(savedRun.content, '这只是本地测试的旧讨论，保留最初的猜想。');
        expect((await store.selection(book, 0, text.length)).text, text);
        expect((await store.usageTotals()).attempts, 0);
        expect((await sha256.bind(original.openRead()).first).toString(), hash);
        expect(tester.takeException(), isNull);
        await File('${root.path}/evidence.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'book': book,
            'idea': note.id,
            'run': run.id,
            'sourceSha256': hash,
            'originalTitle': note.title,
            'originalBody': note.body,
            'currentTitle': current.title,
            'currentBody': current.body,
            'originalRunSnapshot': run.snapshot,
            'revisionCount': revisions.length,
            'favorite': current.favorite,
            'deleted': current.deleted,
            'realApiCalls': 0,
            'physicalTouchTested': false,
            'archivedActionsDisabled': true,
          }),
        );
      } catch (e, stack) {
        await File('${root.path}/error.txt').writeAsString('$e\n$stack');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
