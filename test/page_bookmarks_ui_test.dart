import 'dart:io';
import 'dart:async';

import 'package:bandu_reader/data/page_bookmarks.dart';
import 'package:bandu_reader/data/pdf_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/page_bookmarks_page.dart';
import 'package:bandu_reader/ui/pdf_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show closeTestStore;
import 'helpers/real_ui_wait.dart';

class _ControlledBookmarks extends PageBookmarkRepository {
  _ControlledBookmarks(super.store);
  Completer<void>? saveGate, deleteGate;
  @override
  Future<int> save({
    required int bookId,
    required String kind,
    required Map<String, dynamic> anchor,
    String label = '',
    String note = '',
  }) async {
    final gate = saveGate;
    saveGate = null;
    if (gate != null) await gate.future;
    return super.save(
      bookId: bookId,
      kind: kind,
      anchor: anchor,
      label: label,
      note: note,
    );
  }

  @override
  Future<void> delete(int bookId, int id) async {
    final gate = deleteGate;
    deleteGate = null;
    if (gate != null) await gate.future;
    await super.delete(bookId, id);
  }
}

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'page bookmarks and PDF options fit $size and reach beyond twenty records',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        late Directory root;
        late ReaderStore store;
        late _ControlledBookmarks repo;
        late int id;
        await tester.runAsync(() async {
          root = await Directory.systemTemp.createTemp('bandu-page-marks-ui-');
          store = ReaderStore(File('${root.path}/reader.sqlite'));
          repo = _ControlledBookmarks(store);
          id = await store.addBook(
            '书签测试',
            '${root.path}/source.pdf',
            kind: 'pdf',
          );
          await store.preparePdfIndex(id, '${root.path}/source.pdf', 25);
          for (var i = 0; i < 21; i++) {
            await repo.save(
              bookId: id,
              kind: 'pdf',
              anchor: PdfPosition(i).toJson(),
              label: '书签 ${i + 1}',
              note: '一条足够长的附注，测试窄屏与多行展示。' * 8,
            );
          }
        });
        PageBookmark? opened;
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: PageBookmarksPage(
                repository: repo,
                bookId: id,
                onOpen: (mark) => opened = mark,
              ),
            ),
          );
          await waitForRealUi(
            tester,
            () => find.text('1–20').evaluate().isNotEmpty,
            reason: 'Bookmark state 1–20 not reached',
          );
          expect(find.text('1–20'), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.tap(find.byTooltip('下一组书签'));
          await waitForRealUi(
            tester,
            () => find.text('21–21').evaluate().isNotEmpty,
            reason: 'Bookmark state 21–21 not reached',
          );
          expect(find.text('21–21'), findsOneWidget);
          await tester.tap(find.text('书签 21'));
          expect(opened!.page, 20);
          await tester.tap(find.byTooltip('书签操作'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('编辑名称与附注'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField).first, '已编辑');
          final saveGate = Completer<void>();
          repo.saveGate = saveGate;
          await tester.tap(find.widgetWithText(FilledButton, '保存'));
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.byType(LinearProgressIndicator), findsOneWidget);
          expect(
            tester
                .widget<PopupMenuButton<String>>(
                  find.byWidgetPredicate(
                    (widget) =>
                        widget is PopupMenuButton<String> &&
                        widget.tooltip == '书签操作',
                  ),
                )
                .enabled,
            false,
          );
          saveGate.complete();
          await waitForRealUi(
            tester,
            () =>
                find.widgetWithText(ListTile, '已编辑').evaluate().isNotEmpty &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty &&
                find.byType(AlertDialog).evaluate().isEmpty,
            reason: 'Bookmark state 已编辑 not reached',
          );
          expect(find.text('已编辑'), findsOneWidget);
          await tester.tap(find.byTooltip('书签操作'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('删除'));
          await tester.pumpAndSettle();
          final deleteGate = Completer<void>();
          repo.deleteGate = deleteGate;
          await tester.tap(find.widgetWithText(FilledButton, '删除'));
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.byType(LinearProgressIndicator), findsOneWidget);
          expect(
            tester
                .widget<PopupMenuButton<String>>(
                  find.byWidgetPredicate(
                    (widget) =>
                        widget is PopupMenuButton<String> &&
                        widget.tooltip == '书签操作',
                  ),
                )
                .enabled,
            false,
          );
          deleteGate.complete();
          await waitForRealUi(
            tester,
            () =>
                find.text('1–20').evaluate().isNotEmpty &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty,
            reason: 'Bookmark state 1–20 not reached',
          );
          expect(find.text('1–20'), findsOneWidget);
          expect(tester.takeException(), isNull);
          PdfReadingOptions? saved;
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: FilledButton(
                    onPressed: () async => saved = await showPdfSettings(
                      context,
                      const PdfReadingOptions(),
                    ),
                    child: const Text('设置'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('设置'));
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(ChoiceChip, '单页翻页'));
          await tester.tap(find.widgetWithText(ChoiceChip, '整页显示'));
          await tester.tap(find.widgetWithText(FilledButton, '保存'));
          await tester.pumpAndSettle();
          expect(saved, const PdfReadingOptions(mode: 'paged', fit: 'page'));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() => root.delete(recursive: true));
        }
      },
    );
  }
}
