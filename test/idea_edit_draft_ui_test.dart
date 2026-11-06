import 'dart:async';

import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/edit_draft.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/revision_context.dart';
import 'package:bandu_reader/ui/idea_editor.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

class _Ideas extends IdeaRepository {
  _Ideas(super.store);
  int reads = 0, writes = 0, failReads = 0, failWrites = 0;
  Completer<String>? delayedRead;

  @override
  Future<String> readEditDraft(Idea owner) async {
    reads++;
    final value = await super.readEditDraft(owner);
    if (failReads > 0) {
      failReads--;
      throw StateError('synthetic draft read failure');
    }
    final pending = delayedRead;
    if (pending != null) {
      delayedRead = null;
      return pending.future;
    }
    return value;
  }

  @override
  Future<void> saveEditDraft(Idea owner, String encoded) {
    writes++;
    if (failWrites > 0) {
      failWrites--;
      return Future.error(StateError('synthetic draft write failure'));
    }
    return super.saveEditDraft(owner, encoded);
  }
}

Future<T> _db<T>(WidgetTester tester, Future<T> Function() action) async {
  T? value;
  Object? error;
  StackTrace? trace;
  var done = false;
  final future = action();
  future.then(
    (result) {
      value = result;
      done = true;
    },
    onError: (Object failure, StackTrace stack) {
      error = failure;
      trace = stack;
      done = true;
    },
  );
  await waitForRealUi(tester, () => done);
  if (error != null) Error.throwWithStackTrace(error!, trace!);
  return value as T;
}

class _Fixture {
  _Fixture(this.store, this.notes, this.note);
  final ReaderStore store;
  final _Ideas notes;
  final Idea note;
  Completer<void>? releaseQueue;
  Completer<String>? releaseRead;
  static final body = find.byKey(const ValueKey('edit-idea-body'));

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) => IdeaEditorPage(repository: notes, idea: note),
                ),
              ),
              child: const Text('打开编辑'),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> open(WidgetTester tester, {bool pending = false}) async {
    await tester.tap(find.text('打开编辑'));
    await waitForRealUi(
      tester,
      () =>
          body.evaluate().isNotEmpty &&
          (pending || tester.widget<TextField>(body).enabled == true),
    );
    if (pending) {
      // The restore progress indicator intentionally animates until its held
      // I/O completes; finish only the route transition in this fixture.
      await tester.pump(const Duration(milliseconds: 400));
    } else {
      await tester.pumpAndSettle();
    }
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.ensureVisible(body);
    await tester.pump();
    await tester.enterText(body, text);
    FocusManager.instance.primaryFocus?.unfocus();
  }

  Future<IdeaEditDraft?> draft(WidgetTester tester) async =>
      IdeaEditDraft.decode(
        await _db(tester, () => notes.readEditDraft(note)),
        bookId: note.bookId,
      );

  Future<void> back(WidgetTester tester) async {
    await tester.pageBack();
    await waitForRealUi(
      tester,
      () => find.text('打开编辑').hitTestable().evaluate().isNotEmpty,
    );
  }

  Future<void> close(WidgetTester tester) async {
    if (releaseQueue != null && !releaseQueue!.isCompleted) {
      releaseQueue!.complete();
    }
    if (releaseRead != null && !releaseRead!.isCompleted) {
      releaseRead!.complete('');
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await _db(
      tester,
      () => DraftIoQueue.run(store, 'idea-edit:${note.id}', () async {}),
    );
    expect((await _db(tester, store.usageTotals)).attempts, 0);
    await closeTestStore(tester, store);
  }
}

Future<_Fixture> _fixture(WidgetTester tester) async {
  return (await tester.runAsync(() async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final notes = _Ideas(store);
    final book = await store.addBook('编辑草稿合成书', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '银狐在桥边等待。旅人继续阅读。')]);
    final context = IdeaAttachment.original(
      await store.selection(book, 0, 7),
      filterVersion: (await store.filterPolicy(book)).version,
    );
    final note = await notes.add(
      book,
      '原始点子保持原样',
      ['旧标签'],
      title: '原始标题',
      attachments: [context],
    );
    return _Fixture(store, notes, note);
  }))!;
}

IdeaEditDraft _savedDraft(Idea note, String body) => IdeaEditDraft(
  baseCreated: note.created,
  baseUpdated: note.updated,
  title: '编辑草稿标题',
  body: body,
  rawTags: '原草稿标签',
  context: IdeaRevisionContext((
    explanationId: note.explanationId,
    excerpt: note.excerpt,
  ), note.attachments),
);

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [const Size(393, 852), const Size(1280, 800)]) {
    testWidgets(
      'edit autosave survives context removal, background and back without canonical changes; explicit Save commits at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final f = await _fixture(tester);
        try {
          await f.mount(tester);
          await f.open(tester);
          final title = find.byKey(const ValueKey('edit-idea-title'));
          await tester.enterText(title, '尚未生效的新标题');
          await f.type(tester, '这段修改只是草稿🦊');
          final card = find.byKey(
            ValueKey('idea-context-${f.note.attachments.single.key}'),
          );
          await revealControl(tester, card);
          await tester.tap(
            find.descendant(of: card, matching: find.byTooltip('移除这项上下文')),
          );
          await tester.pump(const Duration(milliseconds: 450));
          final stored = await f.draft(tester);
          expect(stored!.body, '这段修改只是草稿🦊');
          expect(stored.title, '尚未生效的新标题');
          expect(stored.context.attachments, isEmpty);
          expect(
            (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
            f.note.body,
          );
          expect(
            await _db(tester, () => f.notes.revisions(f.note.id)),
            isEmpty,
          );

          await f.type(tester, '切后台前最后输入的草稿');
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          await tester.pump();
          expect((await f.draft(tester))!.body, '切后台前最后输入的草稿');
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await f.back(tester);
          await f.open(tester);
          expect(
            tester.widget<TextField>(_Fixture.body).controller!.text,
            '切后台前最后输入的草稿',
          );
          expect(
            find.byKey(
              ValueKey('idea-context-${f.note.attachments.single.key}'),
            ),
            findsNothing,
          );
          final save = find.widgetWithText(FilledButton, '保存修改');
          await revealControl(tester, save);
          await tester.tap(save);
          await waitForRealUi(
            tester,
            () => find.text('打开编辑').hitTestable().evaluate().isNotEmpty,
          );
          final current = (await _db(tester, () => f.notes.byId(f.note.id)))!;
          expect(current.body, '切后台前最后输入的草稿');
          expect(current.title, '尚未生效的新标题');
          expect(current.attachments, isEmpty);
          expect(
            (await _db(
              tester,
              () => f.notes.revisions(f.note.id),
            )).single['body'],
            f.note.body,
          );
          expect(await f.draft(tester), isNull);
        } finally {
          await f.close(tester);
        }
      },
    );
  }

  for (final failed in [false, true]) {
    testWidgets(
      'leaving ${failed ? 'failed' : 'pending'} edit draft load cannot overwrite its original',
      (tester) async {
        final f = await _fixture(tester);
        final original = _savedDraft(f.note, '不可丢失的编辑文字').encode();
        try {
          await _db(tester, () => f.notes.saveEditDraft(f.note, original));
          f.notes.writes = 0;
          if (failed) {
            f.notes.failReads = 1;
          } else {
            f.releaseRead = f.notes.delayedRead = Completer<String>();
          }
          await f.mount(tester);
          await f.open(tester, pending: true);
          if (failed) {
            await waitForRealUi(
              tester,
              () => find
                  .byKey(const ValueKey('retry-edit-idea-draft'))
                  .evaluate()
                  .isNotEmpty,
            );
          }
          expect(tester.widget<TextField>(_Fixture.body).enabled, false);
          await f.back(tester);
          f.releaseRead?.complete(original);
          await tester.pump();
          expect(
            await _db(tester, () => f.notes.readEditDraft(f.note)),
            original,
          );
          expect(f.notes.writes, 0);
          expect(
            (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
            f.note.body,
          );
        } finally {
          await f.close(tester);
        }
      },
    );
  }

  testWidgets(
    'read retry restores the protected draft before enabling editing',
    (tester) async {
      final f = await _fixture(tester);
      try {
        await _db(
          tester,
          () => f.notes.saveEditDraft(
            f.note,
            _savedDraft(f.note, '重试后恢复').encode(),
          ),
        );
        f.notes.failReads = 1;
        await f.mount(tester);
        await f.open(tester, pending: true);
        final retry = find.byKey(const ValueKey('retry-edit-idea-draft'));
        await waitForRealUi(tester, () => retry.evaluate().isNotEmpty);
        expect(tester.widget<TextField>(_Fixture.body).enabled, false);
        await tester.tap(retry);
        await waitForRealUi(
          tester,
          () => tester.widget<TextField>(_Fixture.body).enabled == true,
        );
        expect(
          tester.widget<TextField>(_Fixture.body).controller!.text,
          '重试后恢复',
        );
        await f.type(tester, '恢复后继续编辑');
        await f.back(tester);
        expect((await f.draft(tester))!.body, '恢复后继续编辑');
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'failed exit write keeps editor and old draft; explicit draft retry never commits canonical',
    (tester) async {
      final f = await _fixture(tester);
      try {
        await _db(
          tester,
          () => f.notes.saveEditDraft(
            f.note,
            _savedDraft(f.note, '上次成功草稿').encode(),
          ),
        );
        await f.mount(tester);
        await f.open(tester);
        await f.type(tester, '写入失败仍要保留的新文字');
        f.notes.failWrites = 1;
        await tester.pageBack();
        final retry = find.byKey(const ValueKey('retry-save-edit-idea-draft'));
        await tester.drag(find.byType(ListView).first, const Offset(0, 1000));
        await tester.pumpAndSettle();
        await waitForRealUi(tester, () => retry.evaluate().isNotEmpty);
        expect(find.byType(IdeaEditorPage), findsOneWidget);
        expect((await f.draft(tester))!.body, '上次成功草稿');
        expect(
          tester.widget<TextField>(_Fixture.body).controller!.text,
          '写入失败仍要保留的新文字',
        );
        await revealControl(tester, retry);
        await tester.tap(retry);
        expect((await f.draft(tester))!.body, '写入失败仍要保留的新文字');
        await f.back(tester);
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          f.note.body,
        );
        expect(await _db(tester, () => f.notes.revisions(f.note.id)), isEmpty);
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'a new route waits for the previous route slow draft write; latest edit remains last',
    (tester) async {
      final f = await _fixture(tester);
      try {
        await f.mount(tester);
        await f.open(tester);
        f.releaseQueue = Completer<void>();
        final entered = Completer<void>();
        final blocked = DraftIoQueue.run(
          f.store,
          'idea-edit:${f.note.id}',
          () async {
            entered.complete();
            await f.releaseQueue!.future;
          },
        );
        await tester.pump();
        expect(entered.isCompleted, true);
        await f.type(tester, '旧页面最后一稿');
        await tester.pump(const Duration(milliseconds: 450));
        expect(f.notes.writes, 1);
        // Force disposal as source-navigation/app teardown can do. The actual
        // queued repository write survives; the next route's read must wait.
        await tester.pumpWidget(const SizedBox.shrink());
        await f.mount(tester);
        await f.open(tester, pending: true);
        expect(tester.widget<TextField>(_Fixture.body).enabled, false);
        f.releaseQueue!.complete();
        await _db(tester, () => blocked);
        await waitForRealUi(
          tester,
          () => tester.widget<TextField>(_Fixture.body).enabled == true,
        );
        expect(
          tester.widget<TextField>(_Fixture.body).controller!.text,
          '旧页面最后一稿',
        );
        await f.type(tester, '新页面继续的最终稿');
        await f.back(tester);
        expect((await f.draft(tester))!.body, '新页面继续的最终稿');
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          f.note.body,
        );
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'reverting to the last persisted text queues behind an older pending edit before exit',
    (tester) async {
      final f = await _fixture(tester);
      try {
        final first = _savedDraft(f.note, '上次已保存的草稿 A');
        await _db(tester, () => f.notes.saveEditDraft(f.note, first.encode()));
        f.notes.writes = 0;
        await f.mount(tester);
        await f.open(tester);
        f.releaseQueue = Completer<void>();
        final entered = Completer<void>();
        final blocked = DraftIoQueue.run(
          f.store,
          'idea-edit:${f.note.id}',
          () async {
            entered.complete();
            await f.releaseQueue!.future;
          },
        );
        await tester.pump();
        expect(entered.isCompleted, true);
        await f.type(tester, '随后排队的草稿 B');
        await tester.pump(const Duration(milliseconds: 450));
        expect(f.notes.writes, 1);
        await f.type(tester, first.body);
        await tester.pageBack();
        await tester.pump();
        expect(f.notes.writes, 2);
        expect(find.byType(IdeaEditorPage), findsOneWidget);
        f.releaseQueue!.complete();
        await _db(tester, () => blocked);
        await waitForRealUi(
          tester,
          () => find.text('打开编辑').hitTestable().evaluate().isNotEmpty,
        );
        expect((await f.draft(tester))!.body, first.body);
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          f.note.body,
        );
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'discard cancellation keeps draft; explicit discard resets fields and never revives it on exit',
    (tester) async {
      final f = await _fixture(tester);
      try {
        await _db(
          tester,
          () => f.notes.saveEditDraft(
            f.note,
            _savedDraft(f.note, '要核对的编辑稿').encode(),
          ),
        );
        await f.mount(tester);
        await f.open(tester);
        final discard = find.byKey(const ValueKey('discard-edit-idea-draft'));
        await tester.tap(discard);
        await tester.pumpAndSettle();
        await tester.tap(find.text('保留草稿'));
        await tester.pumpAndSettle();
        expect((await f.draft(tester))!.body, '要核对的编辑稿');
        await tester.tap(discard);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '丢弃草稿'));
        await waitForRealUi(
          tester,
          () =>
              tester.widget<TextField>(_Fixture.body).controller!.text ==
              f.note.body,
        );
        expect(await f.draft(tester), isNull);
        await f.back(tester);
        expect(await f.draft(tester), isNull);
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          f.note.body,
        );
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'conflicting canonical edit requires explicit confirmation and retains both old versions',
    (tester) async {
      final f = await _fixture(tester);
      try {
        await _db(
          tester,
          () => f.notes.saveEditDraft(
            f.note,
            _savedDraft(f.note, '读者恢复的旧编辑稿').encode(),
          ),
        );
        await _db(
          tester,
          () => f.notes.edit(
            f.note.id,
            title: '其他位置的新标题',
            body: '其他位置刚保存的点子',
            tags: ['当前'],
          ),
        );
        await f.mount(tester);
        await f.open(tester);
        expect(find.textContaining('恢复的编辑草稿没有自动覆盖'), findsOneWidget);
        final save = find.widgetWithText(FilledButton, '保存修改');
        await revealControl(tester, save);
        await tester.tap(save);
        await waitForRealUi(
          tester,
          () => find.text('原点子已在其他位置更改').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('保留草稿，暂不保存'));
        await tester.pumpAndSettle();
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          '其他位置刚保存的点子',
        );
        expect((await f.draft(tester))!.body, '读者恢复的旧编辑稿');
        await revealControl(tester, save);
        await tester.tap(save);
        await waitForRealUi(
          tester,
          () => find.text('保存草稿为新版本').evaluate().isNotEmpty,
        );
        await tester.tap(find.text('保存草稿为新版本'));
        await waitForRealUi(
          tester,
          () => find.text('打开编辑').hitTestable().evaluate().isNotEmpty,
        );
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          '读者恢复的旧编辑稿',
        );
        final versions = await _db(tester, () => f.notes.revisions(f.note.id));
        expect(
          versions.map((row) => row['body']),
          containsAll([f.note.body, '其他位置刚保存的点子']),
        );
        expect(await f.draft(tester), isNull);
      } finally {
        await f.close(tester);
      }
    },
  );

  testWidgets(
    'astral text exceeding canonical UTF16 cap is recoverable as an uncommitted draft',
    (tester) async {
      final f = await _fixture(tester);
      final text = '🦊' * 8000;
      try {
        await f.mount(tester);
        await f.open(tester);
        await f.type(tester, text);
        await tester.pump(const Duration(milliseconds: 450));
        expect((await f.draft(tester))!.body, text);
        final save = find.widgetWithText(FilledButton, '保存修改');
        await revealControl(tester, save);
        await tester.tap(save);
        await waitForRealUi(
          tester,
          () => find.textContaining('最多 8000').evaluate().isNotEmpty,
        );
        expect(
          (await _db(tester, () => f.notes.byId(f.note.id)))!.body,
          f.note.body,
        );
        await f.back(tester);
        await f.open(tester);
        expect(tester.widget<TextField>(_Fixture.body).controller!.text, text);
      } finally {
        await f.close(tester);
      }
    },
  );
}
