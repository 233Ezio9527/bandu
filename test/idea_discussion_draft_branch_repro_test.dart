import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

class _OfflineReply extends ChatRequest {
  _OfflineReply(this.capture, this.text);
  final void Function(List<Map<String, String>>) capture;
  final String text;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    capture(messages);
    yield ChatEvent(text: text, usage: 5, finish: 'stop');
  }
}

Finder choose(int id) => find.descendant(
  of: find.byKey(ValueKey(id)),
  matching: find.widgetWithText(TextButton, '从此回答继续'),
);

Future<T> drain<T>(WidgetTester tester, Future<T> action) async {
  var done = false;
  T? value;
  Object? error;
  StackTrace? trace;
  action.then(
    (result) {
      value = result;
      done = true;
    },
    onError: (Object e, StackTrace s) {
      error = e;
      trace = s;
      done = true;
    },
  );
  await waitForRealUi(
    tester,
    () => done,
    reason: 'Controlled FileDB action did not settle',
  );
  if (error != null) Error.throwWithStackTrace(error!, trace!);
  return value as T;
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'reopened idea discussion sends its restored draft only on the explicitly selected branch',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-idea-branch-repro-'),
      ))!;
      final database = File('${temp.path}/reader.sqlite');
      ReaderStore? store;
      IdeaSession? session;
      late Idea note;
      late int book, oldId, latestId;
      final vault = MemoryVault()..values['one'] = 'synthetic-offline-key';
      final sent = <List<Map<String, String>>>[];
      var next = 0;
      IdeaSession createSession(ReaderStore target, IdeaRepository notes) =>
          IdeaSession(
            notes,
            AiRepository(target),
            vault,
            checkSource: (_, _) async {},
            scopeRevision: () => 0,
            available: () => true,
            requestFactory: () =>
                _OfflineReply(sent.add, ++next == 1 ? '旧分支A专属回答' : '新分支B专属回答'),
          );
      final input = find.byKey(const ValueKey('idea-question'));
      final send = find.byWidgetPredicate(
        (w) => w is IconButton && w.tooltip == '发送点子追问',
      );
      Widget page(ReaderStore target, IdeaSession active, Idea currentNote) =>
          MaterialApp(
            home: IdeaHistoryPage(
              repository: IdeaRepository(target),
              session: active,
              bookId: book,
              idea: currentNote,
            ),
          );
      try {
        late ReaderStore initialStore;
        debugPrint('repro: seed start');
        await tester.runAsync(
          () => (() async {
            initialStore = ReaderStore(database);
            store = initialStore;
            book = await initialStore.addBook('离线草稿分支书', '/synthetic.txt');
            await initialStore.addBlocks(book, [const TextBlock(0, 0, '原文')]);
            await initialStore.setState(book, 'ready');
            await AiRepository(initialStore).saveProfile(
              const ApiProfile(
                id: 'one',
                name: '离线接口',
                baseUrl: 'https://example.invalid',
                model: 'offline',
                isDefault: true,
              ),
            );
            final notes = IdeaRepository(initialStore);
            note = await notes.add(book, '个人点子必须保留', ['合成']);
            session = createSession(initialStore, notes);
            await session!.discuss(note);
            oldId = session!.current!.id;
            await session!.discuss(note);
            latestId = session!.current!.id;
          })().timeout(const Duration(seconds: 15)),
        );
        debugPrint('repro: seed complete');
        sent.clear();
        await tester.pumpWidget(page(initialStore, session!, note));
        await waitForRealUi(
          tester,
          () => find.textContaining('接续回答 #$latestId').evaluate().isNotEmpty,
        );
        // Explicitly choose the older valid discussion rather than the default.
        final tile = find.byKey(ValueKey(oldId));
        await revealControl(tester, tile);
        await tester.tap(
          find.descendant(of: tile, matching: find.byType(Text)).first,
        );
        await waitForRealUi(tester, () => choose(oldId).evaluate().isNotEmpty);
        await revealControl(tester, choose(oldId));
        await waitForRealUi(
          tester,
          () => tester.widget<TextButton>(choose(oldId)).onPressed != null,
        );
        await tester.tap(choose(oldId));
        await tester.pump();
        expect(find.textContaining('接续回答 #$oldId'), findsOneWidget);
        debugPrint('repro: original branch selected');
        await tester.enterText(input, '退出前写在旧分支A的草稿');
        await tester.pumpWidget(const SizedBox.shrink());
        session!.dispose();
        session = null;
        await closeTestStore(tester, initialStore);
        store = null;
        final raw = sql.sqlite3.open(
          database.path,
          mode: sql.OpenMode.readOnly,
        );
        try {
          expect(
            raw.select('SELECT body FROM idea_drafts WHERE name=?', [
              'reply:${note.id}',
            ]).single['body'],
            contains('退出前写在旧分支A的草稿'),
          );
          expect(raw.select('SELECT count(*) n FROM idea_runs').single['n'], 2);
        } finally {
          raw.close();
        }
        debugPrint('repro: first library closed');
        final reopened = ReaderStore(database);
        store = reopened;
        await drain(
          tester,
          (() async {
            final notes = IdeaRepository(reopened);
            note = (await notes.byId(note.id))!;
            session = createSession(reopened, notes);
          })(),
        );
        await tester.pumpWidget(page(reopened, session!, note));
        await waitForRealUi(
          tester,
          () =>
              tester.widget<TextField>(input).controller!.text ==
                  '退出前写在旧分支A的草稿' &&
              find.textContaining('接续回答 #').evaluate().isNotEmpty &&
              tester.widget<IconButton>(send).onPressed != null,
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await revealControl(tester, send);
        await tester.tap(send);
        await waitForRealUi(
          tester,
          () =>
              !session!.busy &&
              (session!.current != null || session!.error.isNotEmpty),
          reason:
              'Reopened discussion did not finish its actual offline dispatch',
        );
        debugPrint('repro: reopened draft sent');
        debugPrint(
          'session error=${session!.error},status=${session!.status},calls=${sent.length}',
        );
        debugPrint(
          tester.allWidgets
              .whereType<Text>()
              .map((w) => w.data ?? '')
              .join(' | '),
        );
        expect(
          session!.current,
          isNotNull,
          reason:
              'Actual dispatch must occur before checking its selected branch',
        );
        final actual = session!.current!;
        expect(
          {
            'dispatchedCalls': sent.length,
            'actualParentId': actual.parentId,
            'restoredQuestion': actual.question,
            'sentOldBranchContent': sent.single.any(
              (m) => (m['content'] ?? '').contains('旧分支A专属回答'),
            ),
            'sentNewBranchContent': sent.single.any(
              (m) => (m['content'] ?? '').contains('新分支B专属回答'),
            ),
          },
          {
            'dispatchedCalls': 1,
            'actualParentId': oldId,
            'restoredQuestion': '退出前写在旧分支A的草稿',
            'sentOldBranchContent': true,
            'sentNewBranchContent': false,
          },
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        session?.dispose();
        final closing = store;
        if (closing != null) await closeTestStore(tester, closing);
        await tester.runAsync(() async {
          if (!temp.path.startsWith(Directory.systemTemp.path) ||
              !temp.path
                  .split(Platform.pathSeparator)
                  .last
                  .startsWith('bandu-idea-branch-repro-')) {
            throw StateError('Unexpected fixture path');
          }
          await temp.delete(recursive: true);
        });
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
