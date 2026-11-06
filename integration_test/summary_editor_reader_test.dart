import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_export.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:bandu_reader/ui/summary_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show screenshot, until;

class _EmptyVault implements KeyVault {
  @override
  Future<String?> read(String id) async => null;
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native manual summary, draft restore, old version, PDF and backup preserve originals',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned diagnostic output required');
      }
      final root = await Directory(output).createTemp('summary-v044-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final notes = IdeaRepository(store);
      final session = IdeaSession(
        notes,
        AiRepository(store),
        _EmptyVault(),
        checkSource: (_, _) async {},
        scopeRevision: () => 0,
        available: () => false,
        requestFactory: () =>
            throw StateError('No real or simulated request expected'),
      );
      final capture = GlobalKey();
      tester.testTextInput.register();
      try {
        final imported = await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('合成银狐.txt', Stream.value(utf8.encode('银狐在桥边等待旅人。这里是合成原文。')));
        final book = imported.bookId!;
        await store.saveReadingState(
          book,
          const ReadingState(offset: 4, fontSize: 22),
        );
        await store.saveQuote(await store.selection(book, 0, 2));
        final idea = await notes.add(book, '银狐可能在守护族群，这是我的猜想。', [
          '动物',
        ], title: '银狐种族');
        final run = await notes.createRun(
          bookId: book,
          kind: 'summary',
          question: '归纳种族想法',
          snapshot: jsonEncode({
            'notes': [
              {'id': idea.id, 'body': idea.body, 'excerpt': '解读中的假设：族群关系尚不明确。'},
            ],
          }),
          settings: '{}',
          model: 'offline-seeded',
        );
        const original = 'AI 原稿：银狐的族群关系尚需阅读后续原文确认。';
        await notes.output(run.id, original, 'complete', '', null);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              home: IdeaHistoryPage(
                repository: notes,
                session: session,
                bookId: book,
              ),
            ),
          ),
        );
        await until(
          tester,
          () async => find.text('整理总结 · 保留原稿').evaluate().isNotEmpty,
        );
        await revealControl(tester, find.text('整理总结 · 保留原稿'));
        await tester.tap(find.text('整理总结 · 保留原稿'));
        final field = find.byKey(const ValueKey('summary-edit-body'));
        await until(
          tester,
          () async =>
              find.byType(SummaryEditorPage).evaluate().isNotEmpty &&
              find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        const first = '第一份人工整理：银狐属于何种族群，仍是待验证的问题。';
        await tester.enterText(field, first);
        FocusManager.instance.primaryFocus?.unfocus();
        await revealControl(tester, find.text('保存整理版本'));
        await tester.tap(find.text('保存整理版本'));
        await until(
          tester,
          () async =>
              (await store.latestSummaryEdit(run.id))?.body == first &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/summary-first.png');
        await revealControl(tester, field, delta: -100);
        await tester.enterText(field, '待恢复的草稿：继续整理银狐的种族线索。');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pageBack();
        await until(
          tester,
          () async => find.byType(SummaryEditorPage).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await revealControl(tester, find.text('整理总结 · 保留原稿'));
        await tester.tap(find.text('整理总结 · 保留原稿'));
        await until(
          tester,
          () async => find.text('已恢复未保存的整理草稿').evaluate().isNotEmpty,
        );
        expect(
          tester.widget<TextField>(field).controller!.text,
          '待恢复的草稿：继续整理银狐的种族线索。',
        );
        final second =
            '第二份人工整理。\n${'银狐种族仍有多种可能，需要结合原文核对，不能把推测当作设定。\n' * 90}终点标记。';
        await tester.enterText(field, second);
        FocusManager.instance.primaryFocus?.unfocus();
        await revealControl(tester, find.text('保存整理版本'));
        await tester.tap(find.text('保存整理版本'));
        await until(
          tester,
          () async =>
              (await store.summaryEdits(run.id)).length == 2 &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await revealControl(tester, find.text('载入').last);
        await tester.tap(find.text('载入').last);
        await until(
          tester,
          () async => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await revealControl(tester, field, delta: -100);
        expect(tester.widget<TextField>(field).controller!.text, first);
        await revealControl(tester, find.text('保存整理版本'));
        await tester.tap(find.text('保存整理版本'));
        await until(
          tester,
          () async =>
              (await store.summaryEdits(run.id)).length == 3 &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/summary-versions.png');
        final font = await rootBundle.load(
          'assets/fonts/BanduReportSC-Regular.ttf',
        );
        final pdf = await exportSummaryPdf(
          store,
          Directory('${root.path}/pdf'),
          run.id,
          font.buffer.asUint8List(font.offsetInBytes, font.lengthInBytes),
        );
        final md = await exportIdeas(
          store,
          Directory('${root.path}/markdown'),
          bookId: book,
        );
        final json = await exportIdeas(
          store,
          Directory('${root.path}/json'),
          bookId: book,
          json: true,
        );
        final backup = LibraryBackup(store, root, root);
        final package = await backup.create(Directory('${root.path}/backup'));
        final restored = await backup.inspect(package);
        expect((await notes.run(run.id))!.content, original);
        expect((await notes.byId(idea.id))!.body, idea.body);
        expect((await store.readingState(book)).offset, 4);
        expect((await store.quotes(book)).length, 1);
        expect((await store.usageTotals()).attempts, 0);
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'realApiRequests': 0,
            'runId': run.id,
            'bookId': book,
            'ideaId': idea.id,
            'original': original,
            'first': first,
            'second': second,
            'versions': 3,
            'draftRestored': true,
            'pdf': pdf.path,
            'markdown': md.path,
            'json': json.path,
            'backup': package.path,
            'restored': restored.directory,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        session.dispose();
        await store.close();
        tester.testTextInput.unregister();
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
