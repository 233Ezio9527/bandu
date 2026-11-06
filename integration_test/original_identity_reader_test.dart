import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/helpers/legacy_schema.dart';
import '../test/helpers/picker_stub.dart';
import '../test/reading_workflow_test.dart' show settleDatabase;
import 'analysis_reader_test.dart' show screenshot, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native legacy source identity, duplicate opening and explicit recycle restore',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned diagnostic output required');
      }
      final root = await Directory(output).createTemp('original-v041-'),
          capture = GlobalKey();
      final originals = Directory('${root.path}/originals'),
          database = '${root.path}/reader.sqlite';
      var store = ReaderStore(File(database));
      final oldPicker = FilePicker.platform;
      var requests = 0;
      tester.testTextInput.register();
      try {
        final text =
                '银狐在河岸等候旅人。\n\n${List.generate(2000, (i) => '第 $i 段，银狐在河岸等候旅人，旧信尚未读完。\n\n').join()}',
            raw = utf8.encode(text);
        final offset = text.indexOf('第 1000 段');
        expect(offset, greaterThan(10000));
        final imported = await BookImportJob(
          store,
          originals,
        ).run('旧版导入名.txt', Stream.value(raw));
        expect(imported.status, BookImportStatus.imported);
        final id = imported.bookId!,
            managed = (await store.books()).single.path;
        await store.customStatement('UPDATE books SET title=? WHERE id=?', [
          '改过书名的原书',
          id,
        ]);
        await store.saveReadingState(
          id,
          ReadingState(offset: offset, fontSize: 22),
        );
        await store.saveQuote(await store.selection(id, 0, 2));
        await store.close();
        final legacy = sql.sqlite3.open(database);
        try {
          removeFutureFixtureTables(legacy, 24);
          legacy.execute('PRAGMA user_version=24');
        } finally {
          legacy.close();
        }
        final snapshot = await snapshotBeforeUpgrade(database);
        expect(snapshot, isNotNull);
        store = ReaderStore(File(database));
        Future<String> canonicalHash(ReaderStore sourceStore) async {
          final book = (await sourceStore.books()).single;
          Stream<List<int>> chunks() async* {
            var ordinal = 0;
            while (ordinal < book.blocks) {
              final window = await sourceStore.window(id, ordinal, count: 2);
              expect(window.blocks, isNotEmpty);
              for (final block in window.blocks) {
                yield utf8.encode(block.text);
              }
              ordinal = window.blocks.last.ordinal + 1;
            }
          }

          return (await sha256.bind(chunks()).first).toString();
        }

        Future<void> mount() async {
          await tester.pumpWidget(
            RepaintBoundary(
              key: capture,
              child: BanduApp(
                store: store,
                library: originals,
                container: root,
                vault: MemoryVault(),
                requestFactory: () {
                  requests++;
                  throw StateError('No network in source identity diagnostics');
                },
              ),
            ),
          );
          await settleDatabase(tester);
        }

        void pick() {
          FilePicker.platform = FixturePicker([
            PlatformFile(
              name: '完全不同的文件名.txt',
              size: raw.length,
              readStream: Stream.value(raw),
            ),
          ]);
        }

        final visibleEvidence = <SourceRange>[];
        void captureVisible() {
          final viewport = tester.getRect(
            find.byKey(const ValueKey('chapter-scroll')),
          );
          var requestedVisible = false;
          for (final surface in tester.stateList<EpubSurfaceState>(
            find.byType(EpubSurface),
          )) {
            visibleEvidence.addAll(surface.visibleRanges(viewport));
            final point = surface.pointForSource(offset);
            if (point != null &&
                viewport.contains(point + const Offset(0, 8))) {
              requestedVisible = true;
            }
          }
          expect(
            requestedVisible,
            true,
            reason: 'The retained source position must really be on screen',
          );
        }

        Future<void> verifyReader() async {
          await until(
            tester,
            () async => find.byType(ContinuousReader).evaluate().isNotEmpty,
          );
          await settleDatabase(tester);
          final reader = tester.widget<ContinuousReader>(
            find.byType(ContinuousReader),
          );
          expect(reader.fontSize, 22);
          expect((reader.targetOffset - offset).abs(), lessThanOrEqualTo(120));
          expect(find.byType(ImportReviewDialog), findsNothing);
          expect(find.byType(ImportBatchSettingsDialog), findsNothing);
          expect(find.byType(ImportAnalysisPrompt), findsNothing);
          expect((await store.books()).single.id, id);
          expect((await store.quotes(id)).single.text, '银狐');
          captureVisible();
          expect(
            (await originals.list().where((e) => e is File).toList()).length,
            1,
          );
        }

        await mount();
        pick();
        await tester.tap(find.text('导入'));
        await verifyReader();
        final identity = (await store.originalFingerprint(id))!;
        expect(identity.name, isEmpty);
        expect(identity.fingerprint.bytes, raw.length);
        expect(identity.fingerprint.sha256, sha256.convert(raw).toString());
        await until(
          tester,
          () async => (await store.readRanges(
            id,
            offset - 120,
            offset + 4000,
          )).isNotEmpty,
        );
        captureVisible();
        await screenshot(capture, '${root.path}/reused-reader.png');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await ShelfRepository(store, root).trash(id, true);
        await mount();
        pick();
        await tester.tap(find.text('导入'));
        await until(
          tester,
          () async => find.text('相同文件已在回收站').evaluate().isNotEmpty,
        );
        // The indeterminate import bar intentionally keeps animating behind the
        // modal, so wait only for its transition, not global animation quiescence.
        await tester.pump(const Duration(milliseconds: 350));
        await screenshot(capture, '${root.path}/recycle-choices.png');
        await tester.tap(find.text('恢复并打开'));
        await verifyReader();
        await screenshot(capture, '${root.path}/restored-reader.png');
        expect((await ShelfRepository(store, root).byId(id))!.trashed, false);
        expect((await AiRepository(store).settings(id)).strict, true);
        expect(requests, 0);
        expect((await store.usageTotals()).attempts, 0);
        final ranges = await store.readRanges(id, 0, text.length);
        expect(ranges, isNotEmpty);
        final seen = mergeRanges(visibleEvidence);
        expect(ranges.every((r) => coversRange(seen, r)), true);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        final service = LibraryBackup(store, root, root),
            archive = await service.create(Directory('${root.path}/backup'));
        final preview = await service.inspect(archive),
            restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
        try {
          expect(
            (await restored.originalFingerprint(id))!.fingerprint,
            identity.fingerprint,
          );
          expect((await restored.originalFingerprint(id))!.name, isEmpty);
          expect(await canonicalHash(restored), sha256.convert(raw).toString());
          expect((await restored.quotes(id)).single.text, '银狐');
          expect((await restored.readingState(id)).fontSize, 22);
        } finally {
          await restored.close();
        }
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.41.0',
            'schema': store.schemaVersion,
            'syntheticOnly': true,
            'realApiRequests': requests,
            'legacySnapshot': snapshot,
            'bookId': id,
            'managedSource': managed,
            'sourceBytes': raw.length,
            'sourceUnits': text.length,
            'sourceSha256': sha256.convert(raw).toString(),
            'canonicalSha256Utf8': await canonicalHash(store),
            'requestedOffset': offset,
            'retainedFontSize': 22,
            'legacyFilenameUnknown': true,
            'reusedExistingBook': true,
            'explicitRecycleRestore': true,
            'noNewAnalysisPrompt': true,
            'requestedSourceVisible': true,
            'visibleSourceRanges': [
              for (final r in seen) [r.start, r.end],
            ],
            'selectedSource': [id, 0, 2, '银狐'],
            'backup': archive.path,
            'restoredDirectory': preview.directory,
          }),
        );
        expect(tester.takeException(), isNull);
      } catch (error, stack) {
        if (capture.currentContext != null) {
          await screenshot(capture, '${root.path}/error.png');
        }
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        FilePicker.platform = oldPicker;
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
