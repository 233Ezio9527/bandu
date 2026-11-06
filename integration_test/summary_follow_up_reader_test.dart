import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:bandu_reader/ideas/summary_export.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show screenshot;

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'synthetic-offline-047';
  @override
  Future<void> write(String id, String value) async {
    throw StateError('Not used');
  }

  @override
  Future<void> delete(String id) async {
    throw StateError('Not used');
  }
}

class _Response extends ChatRequest {
  _Response(this.capture);
  final void Function(List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    yield const ChatEvent(text: '### 待验证的想法\n');
    yield const ChatEvent(text: '银狐守桥只是读者的推测，还需要原文证据。');
    yield const ChatEvent(usage: 12, finish: 'stop');
  }
}

Future<void> _wait(WidgetTester tester, bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 45)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (ready()) return;
  }
  throw StateError('Synthetic summary UI timed out');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native summary follow-up retains manual input, selected branch, exports and portable draft',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned output required');
      }
      const seed =
          'D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954';
      final marker =
          jsonDecode(await File('$seed/report.json').readAsString()) as Map;
      if (marker['verified'] != true ||
          marker['units'] != 20000000 ||
          marker['realRequests'] != 0) {
        throw StateError('Synthetic fixture required');
      }
      final root = await Directory(output).createTemp('summary-follow-v047-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      IdeaSession? session;
      final capture = GlobalKey();
      tester.testTextInput.register();
      try {
        final imported =
            await BookImportJob(store, Directory('${root.path}/originals')).run(
              '合成原书.txt',
              File('$seed/originals/navigation-20m.txt').openRead(),
            );
        final book = imported.bookId!;
        await store.saveReadingState(
          book,
          const ReadingState(offset: 26902, fontSize: 22),
        );
        await store.saveQuote(await store.selection(book, 0, 20));
        final ai = AiRepository(store), notes = IdeaRepository(store);
        await ai.saveProfile(
          const ApiProfile(
            id: 'synthetic047',
            name: '合成离线接口',
            baseUrl: 'https://example.invalid',
            model: 'local-synthetic',
            isDefault: true,
          ),
        );
        final requests = <List<Map<String, String>>>[];
        session = IdeaSession(
          notes,
          ai,
          _Vault(),
          checkSource: (_, _) async {},
          scopeRevision: () => 0,
          available: () => true,
          requestFactory: () => _Response(requests.add),
        );
        final note = await notes.add(book, '银狐也许在守桥，不能当成定论。', ['假设']);
        await session.summarize(book, [note.id]);
        final original = session.current!;
        final edit = await store.saveSummaryEdit(
          original.id,
          '读者整理：银狐守桥只是推测，还需核对。',
        );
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
        await _wait(tester, () => find.text('讨论最新整理稿').evaluate().isNotEmpty);
        await revealControl(tester, find.widgetWithText(TextButton, '讨论最新整理稿'));
        await tester.tap(find.widgetWithText(TextButton, '讨论最新整理稿'));
        await _wait(
          tester,
          () => find.textContaining('整理稿 #${edit.id}').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 300));
        final input = find.byKey(const ValueKey('idea-question'));
        await tester.enterText(input, '这个整理稿哪些地方还缺证据？');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/selected-manual.png');
        final send = find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '发送总结追问',
        );
        await tester.tap(send);
        await _wait(
          tester,
          () => !session!.busy && session.current?.parentId == original.id,
        );
        final child = session.current!;
        expect(requests.length, 2);
        expect(jsonEncode(requests.last), contains(edit.body));
        expect(summaryReaderEdit(child)!['id'], edit.id);
        expect((await notes.run(original.id))!.content, original.content);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/follow-up-answer.png');
        await tester.enterText(input, '下一次继续核对银狐的假设');
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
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
        await _wait(
          tester,
          () =>
              tester.widget<TextField>(input).controller!.text ==
              '下一次继续核对银狐的假设',
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/restored-draft.png');
        final draft = SummaryReplyDraft.decode(
          await notes.draft('summary:$book'),
        );
        expect(draft.parentId, child.id);
        final exports = Directory('${root.path}/exports');
        final md = await exportIdeas(
          store,
          Directory('${exports.path}/markdown'),
          json: false,
        );
        final jsonFile = await exportIdeas(
          store,
          Directory('${exports.path}/json'),
          json: true,
        );
        final pdf = await exportSummaryPdf(
          store,
          Directory('${exports.path}/pdf'),
          child.id,
          (await rootBundle.load('assets/fonts/BanduReportSC-Regular.ttf'))
              .buffer
              .asUint8List(),
        );
        final backup = LibraryBackup(store, root, root);
        final archive = await backup.create(
          Directory('${exports.path}/backup'),
        );
        final preview = await backup.inspect(archive);
        final copy = ReaderStore(File('${preview.directory}/reader.sqlite'));
        try {
          expect(
            (await IdeaRepository(copy).run(child.id))!.snapshot,
            child.snapshot,
          );
          expect(
            SummaryReplyDraft.decode(
              await IdeaRepository(copy).draft('summary:$book'),
            ).parentId,
            child.id,
          );
          expect((await copy.readingState(book)).offset, 26902);
        } finally {
          await copy.close();
          preview.discardCredentials();
        }
        final source = File((await store.books()).single.path);
        final digest = (await sha256.bind(source.openRead()).first).toString();
        expect(
          digest,
          '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb',
        );
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'syntheticStreamRequests': requests.length,
            'bookId': book,
            'ideaId': note.id,
            'rootId': original.id,
            'childId': child.id,
            'editId': edit.id,
            'source': source.path,
            'sourceBytes': await source.length(),
            'sourceUnits': 20000000,
            'sourceSha256': digest,
            'markdown': md.path,
            'json': jsonFile.path,
            'pdf': pdf.path,
            'backup': archive.path,
            'restored': preview.directory,
            'draftText': draft.text,
            'draftParent': draft.parentId,
            'originalPreserved': true,
            'manualInputPreserved': true,
            'profilePeakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        session?.dispose();
        await store.close();
        tester.testTextInput.unregister();
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
