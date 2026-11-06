import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/local_font.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/local_font_loader.dart';
import 'package:bandu_reader/ui/reading_preferences.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/helpers/legacy_schema.dart';
import '../test/helpers/picker_stub.dart';
import '../test/helpers/reveal_control.dart';
import '../test/reading_workflow_test.dart' show settleDatabase;
import 'analysis_reader_test.dart' show screenshot, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native local font registration, chrome, canonical selection and portable restore',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned diagnostic output required');
      }
      final root = await Directory(output).createTemp('font-v040-'),
          capture = GlobalKey();
      final originals = Directory('${root.path}/originals');
      var store = ReaderStore(File('${root.path}/reader.sqlite'));
      final oldPicker = FilePicker.platform;
      var requests = 0;
      tester.testTextInput.register();
      try {
        const text = '第一章 河岸\n\n银狐等待旅人，原因尚不明确。\n\n林间传来风声，旅人翻开旧信。\n';
        final result = await BookImportJob(
          store,
          originals,
        ).run('原创字体样本.txt', Stream.value(utf8.encode(text)));
        expect(result.status, BookImportStatus.imported);
        final book = result.bookId!;
        final other = await BookImportJob(
          store,
          originals,
        ).run('其他字体样本.txt', Stream.value(utf8.encode('另一段原文。')));
        expect(other.status, BookImportStatus.imported);
        await store.close();
        final old = sql.sqlite3.open('${root.path}/reader.sqlite');
        try {
          removeFutureFixtureTables(old, 23);
          old.execute('PRAGMA user_version=23');
        } finally {
          old.close();
        }
        final snapshot = await snapshotBeforeUpgrade(
          '${root.path}/reader.sqlite',
        );
        expect(snapshot, isNotNull);
        store = ReaderStore(File('${root.path}/reader.sqlite'));
        final fontData = await rootBundle.load(
              'assets/fonts/BanduReportSC-Regular.ttf',
            ),
            bytes = fontData.buffer.asUint8List(
              fontData.offsetInBytes,
              fontData.lengthInBytes,
            );
        final picker = FixturePicker([
          PlatformFile(
            name: '自选阅读字体.ttf',
            size: bytes.length,
            readStream: Stream.value(bytes),
          ),
        ]);
        FilePicker.platform = picker;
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
                throw StateError('No network in font diagnostics');
              },
            ),
          ),
        );
        await settleDatabase(tester);
        await revealControl(tester, find.text('原创字体样本'));
        await tester.tap(find.text('原创字体样本'));
        await until(
          tester,
          () async =>
              find.byType(ContinuousReader).evaluate().isNotEmpty &&
              find.byTooltip('阅读排版').hitTestable().evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        await screenshot(capture, '${root.path}/system-reader.png');
        await tester.tap(find.byTooltip('阅读排版'));
        await tester.pumpAndSettle();
        await revealControl(
          tester,
          find.byKey(const ValueKey('import-local-font')),
        );
        await tester.tap(find.byKey(const ValueKey('import-local-font')));
        await until(
          tester,
          () async =>
              find.text('自选阅读字体.ttf').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        final entry = (await store.localFonts()).single;
        expect(entry.id, 'local:${sha256.convert(bytes)}');
        expect(LocalFontSession.shared.admittedBytes, bytes.length);
        expect(picker.withDataSeen, false);
        expect(picker.readStreamSeen, true);
        await screenshot(capture, '${root.path}/font-preview.png');
        await revealControl(
          tester,
          find.byKey(const ValueKey('save-reading-options')),
        );
        await tester.tap(find.byKey(const ValueKey('save-reading-options')));
        await until(
          tester,
          () async =>
              find.byType(ReadingPreferencesPage).evaluate().isEmpty &&
              find.byType(ContinuousReader).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        expect(
          tester
              .widget<ContinuousReader>(find.byType(ContinuousReader))
              .options
              .font,
          entry.id,
        );
        await screenshot(capture, '${root.path}/font-reader.png');
        final a = text.indexOf('银狐'), b = text.indexOf('。') + 1;
        final body = tester.state<EpubSurfaceState>(
              find.byType(EpubSurface).first,
            ),
            from = body.pointForSource(a),
            to = body.pointForSource(b);
        expect(from, isNotNull);
        expect(to, isNotNull);
        final gesture = await tester.startGesture(
          from! + const Offset(0, 8),
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveTo(to! + const Offset(0, 8));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存划线'));
        await settleDatabase(tester);
        final quote = (await store.quotes(book)).single;
        expect(
          [quote.start, quote.end, quote.text],
          [a, b, text.substring(a, b)],
        );
        final state = tester.state(find.byType(ContinuousReader));
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await settleDatabase(tester);
        expect(find.byTooltip('更多'), findsNothing);
        expect(
          find.byKey(const ValueKey('explain-visible')).hitTestable(),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('book-ideas')).hitTestable(),
          findsOneWidget,
        );
        expect(
          identical(state, tester.state(find.byType(ContinuousReader))),
          true,
        );
        await screenshot(capture, '${root.path}/collapsed-reader.png');
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await settleDatabase(tester);
        await tester.tap(find.byTooltip('返回书架'));
        await settleDatabase(tester);
        await revealControl(tester, find.text('原创字体样本'));
        await tester.tap(find.text('原创字体样本'));
        await until(
          tester,
          () async => find.byType(ContinuousReader).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        expect(
          tester
              .widget<ContinuousReader>(find.byType(ContinuousReader))
              .options
              .font,
          entry.id,
        );
        expect(LocalFontSession.shared.admittedBytes, bytes.length);
        await tester.tap(find.byKey(const ValueKey('toggle-reading-chrome')));
        await settleDatabase(tester);
        final shelf = ShelfRepository(store, root);
        expect((await shelf.experience(book)).chromeHidden, true);
        expect((await shelf.experience(other.bookId!)).chromeHidden, false);
        expect((await shelf.reading(other.bookId!)).font, 'sans');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        final service = LibraryBackup(store, root, root),
            archive = await service.create(Directory('${root.path}/backup'));
        final preview = await service.inspect(archive),
            restored = ReaderStore(File('${preview.directory}/reader.sqlite'));
        try {
          expect(await restored.localFontBytes(entry.id), bytes);
          expect(
            (await ShelfRepository(
              restored,
              Directory(preview.directory),
            ).reading(book)).font,
            entry.id,
          );
          expect(
            (await ShelfRepository(
              restored,
              Directory(preview.directory),
            ).experience(book)).chromeHidden,
            true,
          );
          expect((await restored.quotes(book)).single.text, quote.text);
        } finally {
          await restored.close();
        }
        expect((await store.selection(book, 0, text.length)).text, text);
        expect((await AiRepository(store).settings(book)).strict, true);
        expect((await store.usageTotals()).attempts, 0);
        expect(requests, 0);
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.40.0',
            'schema': store.schemaVersion,
            'syntheticOnly': true,
            'realApiRequests': requests,
            'legacySnapshot': snapshot,
            'fontId': entry.id,
            'fontBytes': bytes.length,
            'fontSha256': sha256.convert(bytes).toString(),
            'family': localFontFamily(entry.id),
            'admittedBytes': LocalFontSession.shared.admittedBytes,
            'engineRegistered': true,
            'readerStateRetained': true,
            'perBookChrome': true,
            'explicitPickerVerified': true,
            'selectedSource': [book, a, b, quote.text],
            'canonicalSha256Utf8': sha256.convert(utf8.encode(text)).toString(),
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
