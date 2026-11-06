import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/picker_stub.dart';
import 'helpers/import_review_driver.dart';
import 'reading_workflow_test.dart' show closeTestStore;

Future<void> waitForImportUi(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 300; i++) {
    await tester.pump(const Duration(milliseconds: 30));
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  throw TestFailure('Import UI did not reach the expected state');
}

PlatformFile _fixture(String name, String encoding) {
  final file = File('test/fixtures/encodings/$encoding.txt');
  return PlatformFile(
    name: name,
    size: file.lengthSync(),
    path: file.absolute.path,
    readStream: file.openRead(),
  );
}

void main() {
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets('actual encoding/body/chapter preview fits $platform $size', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showImportReview(
                    context,
                    File('test/fixtures/encodings/gbk.txt'),
                    '用于测试很长文件名的小说章节与编码显示.txt',
                    const ImportReviewSettings(),
                  ),
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开'));
        await waitForImportReview(tester);
        expect(
          find.byKey(const ValueKey('import-body-preview')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<SelectableText>(
                find.byKey(const ValueKey('import-body-preview')),
              )
              .data,
          contains('明天再走'),
        );
        expect(tester.takeException(), isNull);
        await confirmImportReview(tester);
        await tester.pumpAndSettle();
        expect(find.byType(ImportReviewDialog), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      }, variant: TargetPlatformVariant({platform}));
    }
    testWidgets(
      'mixed batch preserves successes and rejects malformed tails before publishing on $platform',
      (tester) async {
        await tester.binding.setSurfaceSize(
          platform == TargetPlatform.android
              ? const Size(393, 852)
              : const Size(1280, 800),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        late Directory temp;
        await tester.runAsync(
          () async =>
              temp = await Directory.systemTemp.createTemp('bandu-batch-ui-'),
        );
        final store = ReaderStore.forTest(NativeDatabase.memory());
        var requests = 0;
        final picker = FixturePicker([
          _fixture('第一本GBK.txt', 'gbk'),
          _fixture('跳过.txt', 'utf8'),
          PlatformFile(
            name: '末尾损坏.txt',
            size: 70001,
            readStream: Stream.value([...List.filled(70000, 65), 255]),
          ),
          _fixture('最后一本UTF16.txt', 'utf16le'),
        ]);
        FilePicker.platform = picker;
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory('${temp.path}/originals'),
              requestFactory: () {
                requests++;
                throw StateError('No automatic network during import');
              },
            ),
          );
          await tester.pump();
          await tester.tap(find.text('导入'));
          await confirmImportBatch(tester);
          for (final name in [
            '第一本GBK.txt',
            '跳过.txt',
            '末尾损坏.txt',
            '最后一本UTF16.txt',
          ]) {
            if (name == '末尾损坏.txt') {
              await waitForImportUi(
                tester,
                () =>
                    find.text(name).evaluate().isNotEmpty &&
                    find
                        .byKey(const ValueKey('import-review-error'))
                        .evaluate()
                        .isNotEmpty,
              );
              expect(importReviewReady(tester), false);
              expect(
                (await tester.runAsync(store.books))!
                    .any((b) => b.title == '末尾损坏'),
                false,
              );
              await tester.tap(find.text('跳过此文件'));
            } else {
              await waitForImportReview(tester, name: name);
              if (name == '第一本GBK.txt') {
                expect(await tester.runAsync(store.books), isEmpty);
              }
              if (name == '跳过.txt') {
                await tester.tap(find.text('跳过此文件'));
              } else {
                await confirmImportReview(tester);
              }
            }
          }
          await waitForImportUi(
            tester,
            () => find.text('导入结果').evaluate().isNotEmpty,
          );
          expect(find.text('成功 2 / 4 本'), findsOneWidget);
          expect(picker.multipleSeen, isTrue);
          expect(picker.withDataSeen, isFalse);
          expect(picker.readStreamSeen, isTrue);
          final books = await tester.runAsync(store.books);
          expect(books!.length, 2);
          expect(books.where((b) => b.state == 'ready').length, 2);
          expect(books.where((b) => b.state == 'failed'), isEmpty);
          expect(books.any((b) => b.title == '末尾损坏'), false);
          expect(books.any((b) => b.title == '跳过'), isFalse);
          expect(find.byType(EpubSurface), findsNothing);
          expect(requests, 0);
          expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() => temp.delete(recursive: true));
        }
      },
      variant: TargetPlatformVariant({platform}),
    );
  }
  testWidgets(
    'pause closes a stalled second stream and never starts the third file',
    (tester) async {
      late Directory temp;
      await tester.runAsync(
        () async =>
            temp = await Directory.systemTemp.createTemp('bandu-batch-pause-'),
      );
      final store = ReaderStore.forTest(NativeDatabase.memory());
      var secondStarted = false, secondCancelled = false, thirdStarted = false;
      final second = StreamController<List<int>>(
        onListen: () => secondStarted = true,
        onCancel: () => secondCancelled = true,
      );
      final third = StreamController<List<int>>(
        onListen: () => thirdStarted = true,
      );
      FilePicker.platform = FixturePicker([
        _fixture('已完成.txt', 'utf8'),
        PlatformFile(name: '等待中.txt', size: 1, readStream: second.stream),
        PlatformFile(name: '尚未开始.txt', size: 1, readStream: third.stream),
      ]);
      try {
        await tester.pumpWidget(
          BanduApp(store: store, library: Directory('${temp.path}/originals')),
        );
        await tester.tap(find.text('导入'));
        await confirmImportBatch(tester);
        await confirmImportReview(tester);
        await waitForImportUi(
          tester,
          () =>
              secondStarted &&
              find.byType(ImportReviewDialog).evaluate().isEmpty,
        );
        await tester.tap(find.text('暂停'));
        await waitForImportUi(
          tester,
          () => find.text('导入结果').evaluate().isNotEmpty,
        );
        expect(find.text('成功 1 / 3 本'), findsOneWidget);
        expect(secondCancelled, isTrue);
        expect(thirdStarted, isFalse);
        expect((await tester.runAsync(store.books))!.length, 1);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => temp.delete(recursive: true));
        unawaited(second.close());
        unawaited(
          third.close(),
        ); // An unlistened single-subscription stream has no done consumer.
      }
    },
  );
}
