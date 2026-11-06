import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/picker_stub.dart';
import 'helpers/import_review_driver.dart';
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

Future<void> withReader(
  WidgetTester tester, {
  bool recycled = false,
  required Future<void> Function(
    ReaderStore store,
    int book,
    Directory originals,
  )
  run,
}) async {
  final (root, originals, store, book, bytes) = (await tester.runAsync(
    () async {
      final parent = Directory('D:/codex-toolchains/temp/bandu');
      await parent.create(recursive: true);
      final root = await parent.createTemp('duplicate-ui-v041-'),
          originals = Directory('${root.path}/originals');
      final store = ReaderStore.forTest(NativeDatabase.memory()),
          bytes = utf8.encode('银狐停在桥边，旅人读着旧信。\n天色渐晚。');
      final imported = await BookImportJob(
        store,
        originals,
      ).run('原始文件.txt', Stream.value(bytes));
      expect(imported.status, BookImportStatus.imported);
      final book = imported.bookId!;
      await store.customStatement('UPDATE books SET title=? WHERE id=?', [
        '自定义书名',
        book,
      ]);
      await store.saveReadingState(
        book,
        const ReadingState(offset: 3, fontSize: 22),
      );
      await store.saveQuote(await store.selection(book, 0, 2));
      if (recycled) await ShelfRepository(store, root).trash(book, true);
      return (root, originals, store, book, bytes);
    },
  ))!;
  var requests = 0;
  try {
    FilePicker.platform = FixturePicker([
      PlatformFile(
        name: '不同文件名.txt',
        size: bytes.length,
        readStream: Stream.value(bytes),
      ),
    ]);
    await tester.pumpWidget(
      BanduApp(
        store: store,
        library: originals,
        container: root,
        vault: MemoryVault(),
        requestFactory: () {
          requests++;
          throw StateError('No network in duplicate UI fixture');
        },
      ),
    );
    await settleDatabase(tester);
    await tester.tap(find.text('导入'));
    await run(store, book, originals);
    expect(requests, 0);
    expect((await store.usageTotals()).attempts, 0);
    expect((await store.quotes(book)).single.text, '银狐');
    expect(tester.takeException(), isNull);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await closeTestStore(tester, store);
    if (!root.path
        .replaceAll('\\', '/')
        .contains('/temp/bandu/duplicate-ui-v041-')) {
      throw StateError('Unexpected test root');
    }
    await tester.runAsync(() => root.delete(recursive: true));
  }
}

void main() {
  setUp(() => FilePicker.platform = FixturePicker([]));
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'duplicate file opens the existing reader without a new review or analysis prompt at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await withReader(
            tester,
            run: (store, book, originals) async {
              await waitForRealUi(
                tester,
                () => find.byType(ContinuousReader).evaluate().isNotEmpty,
              );
              await settleDatabase(tester);
              expect(find.byType(ImportReviewDialog), findsNothing);
              expect(find.byType(ImportAnalysisPrompt), findsNothing);
              expect(find.text('自定义书名'), findsOneWidget);
              expect(
                tester
                    .widget<ContinuousReader>(find.byType(ContinuousReader))
                    .fontSize,
                22,
              );
              expect((await store.books()).single.id, book);
              expect((await store.originalFingerprint(book))!.name, '原始文件.txt');
              final files = await tester.runAsync(
                () => originals.list().where((e) => e is File).toList(),
              );
              expect(files!.length, 1);
            },
          );
        },
        variant: TargetPlatformVariant({platform}),
      );
    }
    for (final action in ['取消', '另存副本', '恢复并打开']) {
      testWidgets(
        'recycled duplicate $action has an explicit outcome on $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(393, 852));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await withReader(
            tester,
            recycled: true,
            run: (store, book, originals) async {
              await waitForRealUi(
                tester,
                () => find.text('相同文件已在回收站').evaluate().isNotEmpty,
              );
              await tester.pump(const Duration(milliseconds: 350));
              final button = find.descendant(
                of: find.byType(AlertDialog),
                matching: find.text(action),
              );
              expect(button.hitTestable(), findsOneWidget);
              await tester.tap(button);
              if (action == '另存副本') {
                await waitForImportReview(tester);
                expect(await tester.runAsync(store.books), isEmpty);
                await confirmImportReview(tester);
              }
              if (action == '取消') {
                await waitForRealUi(
                  tester,
                  () =>
                      find.byType(AlertDialog).evaluate().isEmpty &&
                      find.byType(LinearProgressIndicator).evaluate().isEmpty,
                );
                expect(await store.books(), isEmpty);
                expect(find.byType(ContinuousReader), findsNothing);
              } else {
                await waitForRealUi(
                  tester,
                  () => find.byType(ContinuousReader).evaluate().isNotEmpty,
                );
                await settleDatabase(tester);
                final active = (await store.books()).single;
                if (action == '恢复并打开') {
                  expect(active.id, book);
                  expect(
                    tester
                        .widget<ContinuousReader>(find.byType(ContinuousReader))
                        .fontSize,
                    22,
                  );
                } else {
                  expect(active.id, isNot(book));
                  expect(
                    (await store.originalFingerprint(active.id))!.name,
                    '不同文件名.txt',
                  );
                }
              }
              final row = await store
                  .customSelect(
                    'SELECT COALESCE(trashed,0) n FROM book_library WHERE book_id=$book',
                  )
                  .getSingle();
              expect(row.read<int>('n'), action == '恢复并打开' ? 0 : 1);
            },
          );
        },
        variant: TargetPlatformVariant({platform}),
      );
    }
  }
}
