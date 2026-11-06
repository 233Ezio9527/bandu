import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

class _ControlledDrafts extends IdeaRepository {
  _ControlledDrafts(super.store, this.reads);
  final List<Future<String>> reads;
  int writes = 0;
  int readCalls = 0;
  @override
  Future<String> draft(String name) {
    readCalls++;
    return reads.isEmpty ? super.draft(name) : reads.removeAt(0);
  }

  @override
  Future<void> saveDraft(String name, String body) {
    writes++;
    return super.saveDraft(name, body);
  }
}

Widget _app(_ControlledDrafts notes, int book) => MaterialApp(
  home: Builder(
    builder: (context) => Scaffold(
      body: TextButton(
        onPressed: () => Navigator.push<void>(
          context,
          MaterialPageRoute(
            builder: (_) => IdeaComposePage(
              repository: notes,
              bookId: book,
              bookTitle: '合成书',
            ),
          ),
        ),
        child: const Text('打开草稿'),
      ),
    ),
  ),
);

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final failure in [false, true]) {
    testWidgets(
      'leaving ${failure ? 'damaged' : 'pending'} draft never overwrites the original',
      (tester) async {
        late ReaderStore store;
        late int book;
        final ready = Completer<String>();
        final original = failure
            ? '{"body":"不能丢失的文字","tags":"","context":[]}'
            : '{"body":"不能丢失的文字","tags":""}';
        await tester.runAsync(() async {
          store = ReaderStore.forTest(NativeDatabase.memory());
          book = await store.addBook('合成书', '/synthetic.txt');
          await IdeaRepository(store).saveDraft('new:$book:0', original);
        });
        final notes = _ControlledDrafts(store, [ready.future]);
        try {
          await tester.pumpWidget(_app(notes, book));
          await tester.tap(find.text('打开草稿'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(
            tester
                .widget<TextField>(find.byKey(const ValueKey('idea-body')))
                .enabled,
            false,
          );
          if (failure) {
            ready.complete(original);
            await waitForRealUi(
              tester,
              () => find.text('重试读取草稿').evaluate().isNotEmpty,
            );
          }
          await tester.pageBack();
          await tester.pumpAndSettle();
          if (!ready.isCompleted) ready.complete(original);
          await settleDatabase(tester);
          expect(notes.writes, 0);
          await tester.runAsync(() async {
            expect(await IdeaRepository(store).draft('new:$book:0'), original);
            expect((await store.usageTotals()).attempts, 0);
          });
          expect(tester.takeException(), isNull);
        } finally {
          if (!ready.isCompleted) ready.complete(original);
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }

  testWidgets(
    'retry restores a legacy plain-text draft before allowing edits',
    (tester) async {
      late ReaderStore store;
      late int book;
      final first = Completer<String>(), second = Completer<String>();
      const original = '旧版纯文本草稿';
      await tester.runAsync(() async {
        store = ReaderStore.forTest(NativeDatabase.memory());
        book = await store.addBook('合成书', '/synthetic.txt');
        await IdeaRepository(store).saveDraft('new:$book:0', original);
      });
      final notes = _ControlledDrafts(store, [first.future, second.future]);
      try {
        await tester.pumpWidget(_app(notes, book));
        await tester.tap(find.text('打开草稿'));
        await tester.pump(const Duration(milliseconds: 350));
        first.completeError(StateError('Synthetic read failure'));
        await waitForRealUi(
          tester,
          () => find.text('重试读取草稿').evaluate().isNotEmpty,
        );
        expect(notes.writes, 0);
        await tester.tap(find.text('重试读取草稿'));
        await tester.tap(find.text('重试读取草稿'));
        await tester.pump();
        expect(notes.readCalls, 2);
        second.complete(original);
        final body = find.byKey(const ValueKey('idea-body'));
        await waitForRealUi(
          tester,
          () =>
              tester.widget<TextField>(body).enabled == true &&
              tester.widget<TextField>(body).controller!.text == original,
        );
        await tester.enterText(body, '已恢复并继续补充');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 600));
        await settleDatabase(tester);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await settleDatabase(tester);
        await tester.runAsync(() async {
          expect(
            jsonDecode(
              await IdeaRepository(store).draft('new:$book:0'),
            )['body'],
            '已恢复并继续补充',
          );
          expect((await store.usageTotals()).attempts, 0);
        });
        expect(tester.takeException(), isNull);
      } finally {
        if (!first.isCompleted) first.complete(original);
        if (!second.isCompleted) second.complete(original);
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );
}
