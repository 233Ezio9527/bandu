import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide captureImage;
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import '../test/helpers/picker_stub.dart';
import 'navigation_tools_reader_test.dart' show captureImage, settle, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native mixed import: GBK, skip, late invalid UTF-8, 20M UTF-16, reading and backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const largePath = String.fromEnvironment('BANDU_FIXTURE');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('import-v017-');
      final fixtures = Directory(
        p.join(
          Directory(output).parent.parent.path,
          'test',
          'fixtures',
          'encodings',
        ),
      );
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final capture = GlobalKey();
      var requests = 0;
      PlatformFile selected(String name, File file) => PlatformFile(
        name: name,
        size: file.lengthSync(),
        path: file.path,
        readStream: file.openRead(),
      );
      final bad = File('${scratch.path}/bad-input.txt');
      await bad.writeAsBytes([...List.filled(70000, 65), 255]);
      final large = File(largePath);
      expect(await large.length(), 40000002);
      final picker = FixturePicker([
        selected('第一本GBK.txt', File('${fixtures.path}/gbk.txt')),
        selected('跳过.txt', File('${fixtures.path}/utf8.txt')),
        selected('末尾损坏.txt', bad),
        selected('大书UTF16.txt', large),
      ]);
      final previousPicker = FilePicker.platform;
      FilePicker.platform = picker;
      Future<void> stage(String text) async {
        debugPrint('v017 import: $text');
        await File('${scratch.path}/stage.txt')
            .writeAsString(text, flush: true);
      }

      tester.testTextInput.register();
      try {
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${scratch.path}/originals'),
              container: scratch,
              requestFactory: () {
                requests++;
                throw StateError('No network in import test');
              },
            ),
          ),
        );
        await settle(tester);
        await tester.tap(find.text('导入'));
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('import-batch-confirm'))
              .evaluate()
              .isNotEmpty,
        );
        expect(await store.books(), isEmpty);
        await tester.tap(find.byKey(const ValueKey('import-batch-confirm')));
        final watch = Stopwatch()..start();
        for (final name in [
          '第一本GBK.txt',
          '跳过.txt',
          '末尾损坏.txt',
          '大书UTF16.txt',
        ]) {
          await stage('preview $name');
          await until(tester, () async {
            if (find.byType(ImportReviewDialog).evaluate().isEmpty ||
                find.text(name).evaluate().isEmpty) {
              return false;
            }
            if (name == '末尾损坏.txt') {
              return find
                  .byKey(const ValueKey('import-review-error'))
                  .evaluate()
                  .isNotEmpty;
            }
            return find
                .byKey(const ValueKey('import-review-confirm'))
                .evaluate()
                .any((e) => (e.widget as FilledButton).onPressed != null);
          });
          if (name == '第一本GBK.txt') {
            expect(
              tester
                  .widget<SelectableText>(
                    find.byKey(const ValueKey('import-body-preview')),
                  )
                  .data,
              contains('明天再走'),
            );
            await tester.ensureVisible(
              find.byKey(const ValueKey('import-body-preview')),
            );
            await captureImage(capture, '${scratch.path}/gbk-preview.png');
          }
          if (name == '末尾损坏.txt') {
            // The preview validates the complete stream before publication.
            // This invalid tail is skipped from the still-open review dialog;
            // it must never become an active or failed canonical book row.
            expect(
              tester
                  .widget<FilledButton>(
                    find.byKey(const ValueKey('import-review-confirm')),
                  )
                  .onPressed,
              isNull,
            );
            expect((await store.books()).map((book) => book.title), ['第一本GBK']);
            await tester.ensureVisible(
              find.byKey(const ValueKey('import-review-error')),
            );
            await captureImage(
              capture,
              '${scratch.path}/invalid-tail-preview.png',
            );
          }
          if (name == '大书UTF16.txt') {
            expect(find.textContaining('UTF-16 LE'), findsWidgets);
            expect((await store.books()).map((book) => book.title), ['第一本GBK']);
            await tester.ensureVisible(
              find.byKey(const ValueKey('import-body-preview')),
            );
            await captureImage(capture, '${scratch.path}/utf16-preview.png');
          }
          if (name == '跳过.txt' || name == '末尾损坏.txt') {
            await tester.tap(find.text('跳过此文件'));
          } else {
            await tester.tap(
              find.byKey(const ValueKey('import-review-confirm')),
            );
          }
        }
        await until(
          tester,
          () async => find.text('导入结果').evaluate().isNotEmpty,
        );
        watch.stop();
        expect(find.text('成功 2 / 4 本'), findsOneWidget);
        await captureImage(capture, '${scratch.path}/results.png');
        final books = await store.books();
        expect(books.length, 2);
        expect(books.where((b) => b.state == 'ready').length, 2);
        expect(books.where((b) => b.state == 'failed'), isEmpty);
        expect(books.any((b) => b.title == '末尾损坏' || b.title == '跳过'), isFalse);
        expect(
          (await Directory(
            '${scratch.path}/originals',
          ).list().where((entry) => entry is File).toList()).length,
          2,
        );
        final book = books.singleWhere((b) => b.title == '大书UTF16');
        expect(book.units, 20000000);
        expect((await File(book.path).openRead(0, 2).first), [255, 254]);
        expect(picker.multipleSeen, isTrue);
        expect(picker.withDataSeen, isFalse);
        await tester.tap(find.widgetWithText(TextButton, '关闭'));
        await settle(tester);
        await tester.tap(find.text('大书UTF16'));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await settle(tester);
        await captureImage(capture, '${scratch.path}/reader.png');
        await stage('progress navigation in the decoded 20M source');
        await tester.tap(find.byTooltip('更多'));
        await settle(tester);
        await tester.tap(find.text('跳转阅读进度'));
        await settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('progress-percent')),
          '75',
        );
        await tester.tap(find.widgetWithText(FilledButton, '跳转'));
        await settle(tester);
        await tester.tap(find.byTooltip('返回书架'));
        await settle(tester);
        final saved = await store.readingState(book.id);
        expect(saved.offset, greaterThan(14900000));
        expect(await store.readRanges(book.id, 10000000, 10000020), isEmpty);
        await stage(
          'backup and restore including encoding metadata; invalid preview created no source row',
        );
        await store.waitForRecall(book.id);
        final backup = LibraryBackup(store, scratch, scratch);
        final archive = await backup.create(
          Directory('${scratch.path}/backup-work'),
        );
        final preview = await backup.inspect(archive);
        await backup.activate(preview);
        final restoredRoot = await activeLibrary(scratch);
        final restored = ReaderStore(
          File('${restoredRoot.path}/reader.sqlite'),
        );
        try {
          expect((await restored.books()).length, 2);
          expect(
            (await restored.selection(book.id, 0, 100)).text,
            (await store.selection(book.id, 0, 100)).text,
          );
          expect(
            (await restored
                    .customSelect(
                      'SELECT config FROM reading_options WHERE book_id=${book.id}',
                    )
                    .getSingle())
                .read<String>('config'),
            contains('utf16le'),
          );
          expect(
            await restored.customSelect('PRAGMA foreign_key_check').get(),
            isEmpty,
          );
        } finally {
          await restored.close();
        }
        expect(requests, 0);
        expect(tester.takeException(), isNull);
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'units': book.units,
            'selectedFiles': 4,
            'readyBooks': 2,
            'skippedBooks': 2,
            'failedBooks': 0,
            'precommitInvalidFiles': 1,
            'invalidPreviewCreatedCanonicalRow': false,
            'mixedBatchMilliseconds': watch.elapsedMilliseconds,
            'picker': 'fixture stub; system picker dialog not exercised',
            'originalBomRetained': true,
            'encodingMetadataRestored': true,
            'savedPosition': saved.offset,
            'unreadGapPreserved': true,
            'backupBytes': await archive.length(),
            'schema': store.schemaVersion,
            'realRequests': requests,
            'mode': 'Windows Profile software rendering',
            'rssMiB': ProcessInfo.currentRss / 1048576,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
        await stage('verified');
      } catch (e, st) {
        await File('${scratch.path}/error.txt').writeAsString('$e\n$st');
        try {
          await captureImage(capture, '${scratch.path}/error.png');
        } catch (_) {}
        rethrow;
      } finally {
        FilePicker.platform = previousPicker;
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        await store.close();
      }
    },
  );
}
