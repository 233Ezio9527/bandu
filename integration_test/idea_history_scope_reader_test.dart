import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show screenshot;

const _answer = '合成旧回答：这是此前阅读范围下保留的内容。';
const _excerpt = '合成旧解释引用，保留原始版本。';

class _Vault implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    return 'synthetic-native-048';
  }

  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Not used');
  @override
  Future<void> delete(String id) async => throw StateError('Not used');
}

class _Response extends ChatRequest {
  _Response(this.count);
  final void Function() count;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    count();
    yield const ChatEvent(text: '### 合成历史\n\n$_answer');
    yield const ChatEvent(usage: 12, finish: 'stop');
  }
}

Future<void> _wait(WidgetTester tester, bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 45)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (ready()) return;
  }
  throw StateError('History scope UI timed out');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native strict history reveal keeps real stored read ranges and dispatch bounds unchanged',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned synthetic output required');
      }
      const seed =
          'D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954';
      final marker =
          jsonDecode(await File('$seed/report.json').readAsString()) as Map;
      if (marker['verified'] != true ||
          marker['units'] != 20000000 ||
          marker['realRequests'] != 0) {
        throw StateError('Trusted synthetic source required');
      }
      final root = await Directory(output).createTemp('history-scope-v048-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      IdeaSession? session;
      final capture = GlobalKey(), vault = _Vault();
      var position = 40, requests = 0;
      try {
        final imported =
            await BookImportJob(store, Directory('${root.path}/originals')).run(
              '合成原书.txt',
              File('$seed/originals/navigation-20m.txt').openRead(),
            );
        final book = imported.bookId!;
        await store.markRead(book, const [SourceRange(0, 40)]);
        await store.saveReadingState(
          book,
          const ReadingState(offset: 40, fontSize: 22),
        );
        await store.saveQuote(await store.selection(book, 0, 20));
        final ai = AiRepository(store), notes = IdeaRepository(store);
        const profile = ApiProfile(
          id: 'synthetic048',
          name: '合成离线接口',
          baseUrl: 'https://example.invalid',
          model: 'local-synthetic',
          isDefault: true,
        );
        const settings = CompanionSettings(profileId: 'synthetic048');
        await ai.saveProfile(profile);
        await ai.saveSettings(book, settings);
        final origin = await ai.create(
          await store.selection(book, 0, 20),
          profile,
          settings,
        );
        await ai.save(origin.update(content: _excerpt, status: 'complete'));
        final note = await notes.add(
          book,
          '我对银狐的一个猜测，尚未证实。',
          [],
          explanationId: origin.id,
          excerpt: _excerpt,
        );
        session = IdeaSession(
          notes,
          ai,
          vault,
          checkSource: (source, current) async {
            final allowed = await store.permitsSource(
              book,
              SourceRange(source.start, source.end),
              visible: const [],
              position: position,
              historical: current.historicalRead,
            );
            if (!allowed) throw StateError('当前阅读范围不允许该出处');
          },
          scopeRevision: () => position,
          available: () => true,
          requestFactory: () => _Response(() => requests++),
        );
        await session.discuss(note);
        final old = session.current!;
        position = 0;
        await store.saveReadingState(
          book,
          const ReadingState(offset: 0, fontSize: 22),
        );
        final beforeRanges =
            (await store
                    .customSelect(
                      'SELECT start,end FROM read_ranges WHERE book_id=$book ORDER BY start',
                    )
                    .get())
                .map((r) => r.data)
                .toList();
        final beforeKeys = vault.reads;
        Finder answer() => find.byWidgetPredicate(
          (w) => w is AiMarkdown && w.data.contains(_answer),
        );
        Finder send() => find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '发送点子追问',
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              home: IdeaHistoryPage(
                repository: notes,
                session: session,
                bookId: book,
                idea: note,
              ),
            ),
          ),
        );
        final reveal = find.byKey(ValueKey('reveal-history-${old.id}'));
        await _wait(
          tester,
          () =>
              reveal.evaluate().isNotEmpty &&
              tester.widget<IconButton>(send()).onPressed == null,
        );
        expect(answer(), findsNothing);
        await revealControl(tester, reveal);
        await screenshot(capture, '${root.path}/history-folded.png');
        await tester.tap(reveal);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/history-warning.png');
        await tester.tap(find.widgetWithText(FilledButton, '仍然查看'));
        await _wait(tester, () => answer().evaluate().isNotEmpty);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/history-revealed.png');
        expect(tester.widget<IconButton>(send()).onPressed, isNull);
        expect((await store.readingState(book)).offset, 0);
        expect(
          (await store
                  .customSelect(
                    'SELECT start,end FROM read_ranges WHERE book_id=$book ORDER BY start',
                  )
                  .get())
              .map((r) => r.data)
              .toList(),
          beforeRanges,
        );
        await expectLater(session.discuss(note, parent: old), throwsStateError);
        expect(requests, 1);
        expect(vault.reads, beforeKeys);
        expect((await store.usageTotals()).attempts, 1);
        position = 1;
        await store.saveReadingState(
          book,
          const ReadingState(offset: 1, fontSize: 22),
        );
        final state = tester.state<State>(find.byType(IdeaHistoryPage));
        (state as WidgetsBindingObserver).didChangeAppLifecycleState(
          AppLifecycleState.resumed,
        );
        await _wait(
          tester,
          () => answer().evaluate().isEmpty && reveal.evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/history-refolded.png');
        expect((await notes.run(old.id))!.content, old.content);
        expect((await notes.run(old.id))!.snapshot, old.snapshot);
        expect((await notes.byId(note.id))!.body, note.body);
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
            'syntheticStreamRequests': requests,
            'bookId': book,
            'ideaId': note.id,
            'originId': origin.id,
            'runId': old.id,
            'source': source.path,
            'sourceBytes': await source.length(),
            'sourceUnits': 20000000,
            'sourceSha256': digest,
            'rangesBeforeAndAfterReveal': beforeRanges,
            'positionBeforeReveal': 0,
            'positionAfterReveal': 0,
            'positionAfterExplicitScopeChange': 1,
            'vaultReadsBeforeReveal': beforeKeys,
            'vaultReadsAfterReveal': vault.reads,
            'historyFoldedByActualStoredReadPolicy': true,
            'explicitRevealDidNotWidenReadRanges': true,
            'dispatchAfterRevealRejected': true,
            'scopeChangeRevokedReveal': true,
            'originalRecordsPreserved': true,
            'observerCallbackNotPhysicalLifecycle': true,
            'profilePeakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        session?.dispose();
        await store.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
