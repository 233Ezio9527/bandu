import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:bandu_reader/ui/analysis_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/picker_stub.dart';
import 'helpers/import_review_driver.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  testWidgets(
    'single-file import opens an offline parsing choice before full setup',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-import-analysis-'),
      ))!;
      final file = File('test/fixtures/encodings/utf8.txt');
      FilePicker.platform = FixturePicker([
        PlatformFile(
          name: '本地解析样本.txt',
          path: file.absolute.path,
          size: file.lengthSync(),
          readStream: file.openRead(),
        ),
      ]);
      var requests = 0;
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory('${temp.path}/originals'),
            requestFactory: () {
              requests++;
              throw StateError('Network forbidden');
            },
          ),
        );
        await tester.pump();
        await tester.tap(find.text('导入'));
        await waitForImportReview(tester);
        expect(await tester.runAsync(store.books), isEmpty);
        expect(find.byType(ImportAnalysisPrompt), findsNothing);
        expect(requests, 0);
        await confirmImportReview(tester);
        await waitForRealUi(
          tester,
          () => find.byType(ImportAnalysisPrompt).evaluate().isNotEmpty,
        );
        await waitForRealUi(
          tester,
          () => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await tester.tap(find.text('选择解析方式'));
        await waitForRealUi(
          tester,
          () => find.text('选择本书解析方式').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('全文预解析'));
        await tester.pump();
        await tester.tap(find.text('保存并查看估算设置'));
        await waitForRealUi(
          tester,
          () => find.byType(AnalysisPage).evaluate().isNotEmpty,
        );
        expect(find.byType(ImportAnalysisPrompt), findsNothing);
        final book = (await tester.runAsync(store.books))!.single;
        expect(
          (await tester.runAsync(() => store.analysisOptions(book.id)))!.mode,
          'full',
        );
        expect(
          await tester.runAsync(() => store.analysisJobs(book.id)),
          isEmpty,
        );
        expect(requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        FilePicker.platform = FixturePicker(const []);
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
  );

  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    for (final mode in ['none', 'asRead', 'full']) {
      testWidgets('import mode $mode saves locally at $size', (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final id = (await tester.runAsync(
          () => store.addBook('新书', '/new.txt'),
        ))!;
        var dismissed = false, fullSetup = false;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ImportAnalysisPrompt(
                    store: store,
                    book: BookEntry(
                      id,
                      '新书',
                      '/new.txt',
                      0,
                      0,
                      'ready',
                      'text',
                    ),
                    onDismiss: () => dismissed = true,
                    onFullSetup: () => fullSetup = true,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.tap(find.text('选择解析方式'));
        await waitForRealUi(
          tester,
          () => find.text('选择本书解析方式').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
              .groupValue,
          'asRead',
        );
        final label = switch (mode) {
          'none' => '暂不解析',
          'full' => '全文预解析',
          _ => '随阅读解析（默认）',
        };
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        await tester.tap(find.text(mode == 'full' ? '保存并查看估算设置' : '保存方式'));
        await waitForRealUi(tester, () => dismissed);
        final options = (await tester.runAsync(
          () => store.analysisOptions(id),
        ))!;
        expect(options.mode, mode);
        expect(fullSetup, mode == 'full');
        expect(await tester.runAsync(() => store.analysisJobs(id)), isEmpty);
        expect((await tester.runAsync(() => store.usageTotals()))!.attempts, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(store.close);
      });
    }
  }
}
