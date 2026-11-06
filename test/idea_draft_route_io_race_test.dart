import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:bandu_reader/ideas/discussion_draft.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:bandu_reader/ui/summary_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'summary_edits_test.dart' show seedSummary;

enum _Kind { compose, discussion, summaryReply, summaryEdit }

class _Gate {
  final started = Completer<void>(), released = Completer<void>();
  Future<void> wait() {
    if (!started.isCompleted) started.complete();
    return released.future;
  }

  void release() {
    if (!released.isCompleted) released.complete();
  }
}

class _Store extends ReaderStore {
  _Store(super.file);
  _Gate? nextTransaction;
  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) {
    final gate = nextTransaction;
    nextTransaction = null;
    if (gate != null) {
      return gate.wait().then(
        (_) => super.transaction(action, requireNew: requireNew),
      );
    }
    return super.transaction(action, requireNew: requireNew);
  }
}

class _Notes extends IdeaRepository {
  _Notes(super.store);
  _Gate? nextWrite;
  _Gate? nextRead;
  _Gate? nextAdd;
  int readCalls = 0;
  bool failNextWrite = false;
  @override
  Future<Idea> add(
    int bookId,
    String body,
    List<String> tags, {
    int? explanationId,
    String excerpt = '',
    String title = '',
    List<IdeaAttachment> attachments = const [],
  }) async {
    final gate = nextAdd;
    nextAdd = null;
    if (gate != null) await gate.wait();
    return super.add(
      bookId,
      body,
      tags,
      explanationId: explanationId,
      excerpt: excerpt,
      title: title,
      attachments: attachments,
    );
  }

  @override
  Future<String> draft(String name) async {
    readCalls++;
    final gate = nextRead;
    nextRead = null;
    if (gate != null) await gate.wait();
    return super.draft(name);
  }

  @override
  Future<void> saveDraft(String name, String body) async {
    final gate = nextWrite;
    nextWrite = null;
    if (gate != null) await gate.wait();
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('Synthetic draft write failure');
    }
    await super.saveDraft(name, body);
  }
}

class _Fixture {
  _Fixture(this.temp, this.store, this.notes, this.book, this.idea, this.run);
  final Directory temp;
  final _Store store;
  final _Notes notes;
  final int book;
  final Idea idea;
  final IdeaRun run;
  late final session = IdeaSession(
    notes,
    AiRepository(store),
    MemoryVault(),
    checkSource: (_, _) async {},
    scopeRevision: () => 0,
    available: () => false,
    requestFactory: () => throw StateError('Draft IO must never request AI'),
  );
  String name(_Kind kind) => switch (kind) {
    _Kind.compose => 'new:$book:0',
    _Kind.discussion => 'reply:${idea.id}',
    _Kind.summaryReply => 'summary:$book',
    _Kind.summaryEdit => 'summary-edit:${run.id}',
  };
  Widget page(_Kind kind, {int generation = 0, IdeaRepository? repository}) =>
      MaterialApp(
        home: KeyedSubtree(
          key: ValueKey(generation),
          child: switch (kind) {
            _Kind.compose => IdeaComposePage(
              repository: repository ?? notes,
              bookId: book,
              bookTitle: '合成书',
            ),
            _Kind.discussion => IdeaHistoryPage(
              repository: repository ?? notes,
              session: session,
              bookId: book,
              idea: idea,
            ),
            _Kind.summaryReply => IdeaHistoryPage(
              repository: repository ?? notes,
              session: session,
              bookId: book,
            ),
            _Kind.summaryEdit => SummaryEditorPage(
              repository: repository ?? notes,
              run: run,
            ),
          },
        ),
      );
  Finder input(_Kind kind) => find.byKey(
    ValueKey(switch (kind) {
      _Kind.compose => 'idea-body',
      _Kind.summaryEdit => 'summary-edit-body',
      _ => 'idea-question',
    }),
  );
  String text(WidgetTester tester, _Kind kind) => input(kind).evaluate().isEmpty
      ? ''
      : tester.widget<TextField>(input(kind)).controller!.text;
  void block(_Kind kind, _Gate gate) {
    if (kind == _Kind.summaryEdit) {
      store.nextTransaction = gate;
    } else {
      notes.nextWrite = gate;
    }
  }

  static Future<_Fixture> create(
    WidgetTester tester,
  ) async => (await tester.runAsync(() async {
    final temp = await Directory.systemTemp.createTemp('bandu-route-drafts-');
    final store = _Store(File('${temp.path}/reader.sqlite'));
    final notes = _Notes(store);
    final book = await store.addBook('合成书', '/synthetic.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, '合成原文只用于离线草稿保存测试。')]);
    await store.setState(book, 'ready');
    final idea = await notes.add(book, '原始点子不能改动', ['原始']);
    final run = await seedSummary(notes, book);
    final value = _Fixture(temp, store, notes, book, idea, run);
    await notes.saveDraft(
      value.name(_Kind.compose),
      jsonEncode({'body': '原有草稿', 'tags': '原标签', 'title': '原标题'}),
    );
    await notes.saveDraft(value.name(_Kind.discussion), '原有草稿');
    await notes.saveDraft(
      value.name(_Kind.summaryReply),
      SummaryReplyDraft('原有草稿', parentId: run.id).encode(),
    );
    await store.saveSummaryDraft(run.id, '原有草稿');
    return value;
  }))!;
  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    await _drain(tester, store.close());
    await tester.runAsync(() async {
      assert(temp.path.startsWith(Directory.systemTemp.path));
      if (await temp.exists()) await temp.delete(recursive: true);
    });
  }
}

Future<T> _drain<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  T? result;
  Object? error;
  future.then(
    (value) {
      result = value;
      done = true;
    },
    onError: (Object e, StackTrace _) {
      error = e;
      done = true;
    },
  );
  await waitForRealUi(tester, () => done);
  if (error != null) throw error!;
  return result as T;
}

void main() {
  for (final kind in _Kind.values) {
    testWidgets(
      '${kind.name} latest draft survives app disposal and immediate file database close',
      (tester) async {
        final fixture = await _Fixture.create(tester);
        final gate = _Gate();
        Future<void>? closing;
        try {
          await tester.pumpWidget(fixture.page(kind));
          await waitForRealUi(
            tester,
            () => fixture.text(tester, kind) == '原有草稿',
          );
          fixture.block(kind, gate);
          await tester.enterText(fixture.input(kind), '较早草稿');
          await tester.pump(const Duration(milliseconds: 600));
          await waitForRealUi(tester, () => gate.started.isCompleted);
          await tester.enterText(fixture.input(kind), '退出前最后文字🦊');
          await tester.pumpWidget(const SizedBox.shrink());
          var closed = false;
          closing = fixture.store.close().then((_) {
            closed = true;
          });
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 150)),
          );
          await tester.pump();
          expect(
            closed,
            isFalse,
            reason: 'Normal close must drain even draft work not yet dispatched to SQLite',
          );
          gate.release();
          await _drain(tester, closing);
          final db = sqlite.sqlite3.open(
            '${fixture.temp.path}/reader.sqlite',
            mode: sqlite.OpenMode.readOnly,
          );
          try {
            final raw =
                db.select('SELECT body FROM idea_drafts WHERE name=?', [
                      fixture.name(kind),
                    ]).single['body']
                    as String;
            final actual = switch (kind) {
              _Kind.compose => (jsonDecode(raw) as Map)['body'] as String,
              _Kind.summaryReply => SummaryReplyDraft.decode(raw).text,
              _Kind.discussion => DiscussionReplyDraft.decode(raw).text,
              _ => raw,
            };
            expect(actual, '退出前最后文字🦊');
            expect(
              db.select('SELECT body FROM ideas WHERE id=?', [
                fixture.idea.id,
              ]).single['body'],
              '原始点子不能改动',
            );
            expect(
              db.select('SELECT content FROM idea_runs WHERE id=?', [
                fixture.run.id,
              ]).single['content'],
              'AI 原稿',
            );
            expect(
              db.select('SELECT count(*) n FROM ai_usage_attempts').single['n'],
              0,
            );
          } finally {
            db.close();
          }
          expect(tester.takeException(), isNull);
        } finally {
          gate.release();
          if (closing != null) await _drain(tester, closing);
          await fixture.dispose(tester);
        }
      },
    );
  }

  for (final kind in _Kind.values) {
    testWidgets(
      '${kind.name} reopened route and repository wait for older draft writes',
      (tester) async {
        final fixture = await _Fixture.create(tester), gate = _Gate();
        try {
          await tester.pumpWidget(fixture.page(kind));
          await waitForRealUi(
            tester,
            () => fixture.text(tester, kind) == '原有草稿',
          );
          fixture.block(kind, gate);
          await tester.enterText(fixture.input(kind), '较早草稿');
          await tester.pump(const Duration(milliseconds: 600));
          await waitForRealUi(tester, () => gate.started.isCompleted);
          await tester.enterText(fixture.input(kind), '重开时应恢复的最后文字🦊');
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpWidget(
            fixture.page(
              kind,
              generation: 1,
              repository: IdeaRepository(fixture.store),
            ),
          );
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 120)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            fixture.text(tester, kind),
            isNot('原有草稿'),
            reason: 'A new route must not read past an older pending write',
          );
          gate.release();
          await waitForRealUi(
            tester,
            () => fixture.text(tester, kind) == '重开时应恢复的最后文字🦊',
          );
          expect(tester.takeException(), isNull);
        } finally {
          gate.release();
          await fixture.dispose(tester);
        }
      },
    );
  }

  for (final kind in [_Kind.compose, _Kind.summaryEdit]) {
    testWidgets(
      '${kind.name} explicit save and draft clear survive disposal behind an older write',
      (tester) async {
        final fixture = await _Fixture.create(tester), gate = _Gate();
        Future<void>? closing;
        try {
          await tester.pumpWidget(fixture.page(kind));
          await waitForRealUi(
            tester,
            () => fixture.text(tester, kind) == '原有草稿',
          );
          fixture.block(kind, gate);
          await tester.enterText(fixture.input(kind), '先开始写入的旧草稿');
          await tester.pump(const Duration(milliseconds: 600));
          await waitForRealUi(tester, () => gate.started.isCompleted);
          await tester.enterText(fixture.input(kind), '  明确保存的最后正文🦊  ');
          FocusManager.instance.primaryFocus?.unfocus();
          final save = kind == _Kind.compose
              ? find.widgetWithText(OutlinedButton, '仅保存')
              : find.widgetWithText(FilledButton, '保存整理版本');
          await revealControl(tester, save);
          await tester.tap(save);
          await tester.pump();
          await tester.pumpWidget(const SizedBox.shrink());
          closing = fixture.store.close();
          gate.release();
          await _drain(tester, closing);
          final db = sqlite.sqlite3.open(
            '${fixture.temp.path}/reader.sqlite',
            mode: sqlite.OpenMode.readOnly,
          );
          try {
            if (kind == _Kind.compose) {
              expect(
                db.select('SELECT count(*) n FROM ideas WHERE body=?', [
                  '明确保存的最后正文🦊',
                ]).single['n'],
                1,
              );
              expect(
                db.select('SELECT body FROM idea_drafts WHERE name=?', [
                  fixture.name(kind),
                ]).single['body'],
                '',
              );
            } else {
              expect(
                db.select(
                  'SELECT body FROM idea_summary_edits WHERE run_id=?',
                  [fixture.run.id],
                ).single['body'],
                '明确保存的最后正文🦊',
              );
              expect(
                db.select('SELECT body FROM idea_drafts WHERE name=?', [
                  fixture.name(kind),
                ]),
                isEmpty,
              );
            }
            expect(
              db.select('SELECT content FROM idea_runs WHERE id=?', [
                fixture.run.id,
              ]).single['content'],
              'AI 原稿',
            );
            expect(
              db.select('SELECT count(*) n FROM ai_usage_attempts').single['n'],
              0,
            );
          } finally {
            db.close();
          }
          expect(tester.takeException(), isNull);
        } finally {
          gate.release();
          if (closing != null) await _drain(tester, closing);
          await fixture.dispose(tester);
        }
      },
    );
  }

  testWidgets(
    'typing before summary draft restoration preserves its older branch and edit on immediate close',
    (tester) async {
      final fixture = await _Fixture.create(tester), gate = _Gate();
      Future<void>? closing;
      try {
        final extra = await _drain(
          tester,
          seedSummary(fixture.notes, fixture.book),
        );
        final edit = await _drain(
          tester,
          fixture.store.saveSummaryEdit(fixture.run.id, '原分支的整理版本'),
        );
        await _drain(
          tester,
          fixture.notes.saveDraft(
            fixture.name(_Kind.summaryReply),
            SummaryReplyDraft(
              '原有草稿',
              parentId: fixture.run.id,
              editId: edit.id,
            ).encode(),
          ),
        );
        fixture.notes.nextRead = gate;
        await tester.pumpWidget(fixture.page(_Kind.summaryReply));
        await waitForRealUi(
          tester,
          () =>
              gate.started.isCompleted &&
              find.textContaining('接续总结 #${extra.id}').evaluate().isNotEmpty,
        );
        await tester.enterText(
          fixture.input(_Kind.summaryReply),
          '恢复等待时输入的追问🦊',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        closing = fixture.store.close();
        gate.release();
        await _drain(tester, closing);
        final db = sqlite.sqlite3.open(
          '${fixture.temp.path}/reader.sqlite',
          mode: sqlite.OpenMode.readOnly,
        );
        try {
          final draft = SummaryReplyDraft.decode(
            db.select('SELECT body FROM idea_drafts WHERE name=?', [
                  fixture.name(_Kind.summaryReply),
                ]).single['body']
                as String,
          );
          expect(draft.text, '恢复等待时输入的追问🦊');
          expect(draft.parentId, fixture.run.id);
          expect(draft.editId, edit.id);
          expect(
            db.select('SELECT count(*) n FROM ai_usage_attempts').single['n'],
            0,
          );
        } finally {
          db.close();
        }
        expect(tester.takeException(), isNull);
      } finally {
        gate.release();
        if (closing != null) await _drain(tester, closing);
        await fixture.dispose(tester);
      }
    },
  );

  testWidgets(
    'completed summary save stays cleared after dispose close and file reopen',
    (tester) async {
      final fixture = await _Fixture.create(tester);
      ReaderStore? reopened;
      try {
        await tester.pumpWidget(fixture.page(_Kind.summaryEdit));
        await waitForRealUi(
          tester,
          () => fixture.text(tester, _Kind.summaryEdit) == '原有草稿',
        );
        await tester.enterText(
          fixture.input(_Kind.summaryEdit),
          '  明确保存并完成的整理稿🦊  ',
        );
        FocusManager.instance.primaryFocus?.unfocus();
        final save = find.widgetWithText(FilledButton, '保存整理版本');
        await revealControl(tester, save);
        await tester.tap(save);
        await waitForRealUi(
          tester,
          () => find.textContaining('已保存整理版本 #').evaluate().isNotEmpty,
        );
        expect(fixture.text(tester, _Kind.summaryEdit), '明确保存并完成的整理稿🦊');
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, fixture.store.close());
        reopened = ReaderStore(File('${fixture.temp.path}/reader.sqlite'));
        final copy = reopened;
        expect(await _drain(tester, copy.summaryDraft(fixture.run.id)), isNull);
        await tester.pumpWidget(
          MaterialApp(
            home: SummaryEditorPage(
              repository: IdeaRepository(copy),
              run: fixture.run,
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => fixture.text(tester, _Kind.summaryEdit) == '明确保存并完成的整理稿🦊',
        );
        expect(find.text('已恢复未保存的整理草稿'), findsNothing);
        expect(
          (await _drain(
            tester,
            IdeaRepository(copy).run(fixture.run.id),
          ))!.content,
          'AI 原稿',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, copy.close());
        reopened = null;
        final db = sqlite.sqlite3.open(
          '${fixture.temp.path}/reader.sqlite',
          mode: sqlite.OpenMode.readOnly,
        );
        try {
          expect(
            db.select('SELECT body FROM idea_drafts WHERE name=?', [
              fixture.name(_Kind.summaryEdit),
            ]),
            isEmpty,
          );
          expect(
            db.select('SELECT count(*) n FROM ai_usage_attempts').single['n'],
            0,
          );
        } finally {
          db.close();
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        if (reopened != null) await _drain(tester, reopened.close());
        await fixture.dispose(tester);
      }
    },
  );

  testWidgets(
    'failed new-idea draft write does not poison the next saved draft',
    (tester) async {
      final fixture = await _Fixture.create(tester);
      try {
        await tester.pumpWidget(fixture.page(_Kind.compose));
        await waitForRealUi(
          tester,
          () => fixture.text(tester, _Kind.compose) == '原有草稿',
        );
        fixture.notes.failNextWrite = true;
        await tester.enterText(fixture.input(_Kind.compose), '第一次失败');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () => find.text('草稿保存失败，请先复制文字').evaluate().isNotEmpty,
        );
        await tester.enterText(fixture.input(_Kind.compose), '失败后保留的最后文字');
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, DraftIoQueue.drain(fixture.store));
        final raw = await _drain(
          tester,
          IdeaRepository(fixture.store).draft(fixture.name(_Kind.compose)),
        );
        expect((jsonDecode(raw) as Map)['body'], '失败后保留的最后文字');
        expect(tester.takeException(), isNull);
      } finally {
        await fixture.dispose(tester);
      }
    },
  );

  testWidgets(
    'new-idea explicit save is drained even before canonical transaction starts',
    (tester) async {
      final fixture = await _Fixture.create(tester), gate = _Gate();
      Future<void>? closing;
      try {
        await tester.pumpWidget(fixture.page(_Kind.compose));
        await waitForRealUi(
          tester,
          () => fixture.text(tester, _Kind.compose) == '原有草稿',
        );
        await tester.enterText(fixture.input(_Kind.compose), '显式保存必须完成🦊');
        FocusManager.instance.primaryFocus?.unfocus();
        fixture.notes.nextAdd = gate;
        final save = find.widgetWithText(OutlinedButton, '仅保存');
        await revealControl(tester, save);
        await tester.tap(save);
        await waitForRealUi(tester, () => gate.started.isCompleted);
        await tester.pumpWidget(const SizedBox.shrink());
        closing = fixture.store.close();
        gate.release();
        await _drain(tester, closing);
        final db = sqlite.sqlite3.open(
          '${fixture.temp.path}/reader.sqlite',
          mode: sqlite.OpenMode.readOnly,
        );
        try {
          expect(
            db.select('SELECT count(*) n FROM ideas WHERE body=?', [
              '显式保存必须完成🦊',
            ]).single['n'],
            1,
          );
          expect(
            db.select('SELECT body FROM idea_drafts WHERE name=?', [
              fixture.name(_Kind.compose),
            ]).single['body'],
            '',
          );
        } finally {
          db.close();
        }
        expect(tester.takeException(), isNull);
      } finally {
        gate.release();
        if (closing != null) await _drain(tester, closing);
        await fixture.dispose(tester);
      }
    },
  );

  testWidgets(
    'equal draft names in separate file libraries remain independent',
    (tester) async {
      final first = await _Fixture.create(tester),
          second = await _Fixture.create(tester),
          gate = _Gate();
      try {
        expect(first.name(_Kind.compose), second.name(_Kind.compose));
        await tester.pumpWidget(first.page(_Kind.compose));
        await waitForRealUi(
          tester,
          () => first.text(tester, _Kind.compose) == '原有草稿',
        );
        first.block(_Kind.compose, gate);
        await tester.enterText(first.input(_Kind.compose), '第一书库慢速草稿');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(tester, () => gate.started.isCompleted);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(second.page(_Kind.compose, generation: 1));
        await waitForRealUi(
          tester,
          () => second.text(tester, _Kind.compose) == '原有草稿',
        );
        await tester.enterText(second.input(_Kind.compose), '第二书库独立草稿');
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, second.store.close());
        final db = sqlite.sqlite3.open(
          '${second.temp.path}/reader.sqlite',
          mode: sqlite.OpenMode.readOnly,
        );
        try {
          expect(
            (jsonDecode(
              db.select('SELECT body FROM idea_drafts WHERE name=?', [
                    second.name(_Kind.compose),
                  ]).single['body']
                  as String,
            ) as Map)['body'],
            '第二书库独立草稿',
          );
        } finally {
          db.close();
        }
        gate.release();
        await _drain(tester, DraftIoQueue.drain(first.store));
        final raw = await _drain(
          tester,
          IdeaRepository(first.store).draft(first.name(_Kind.compose)),
        );
        expect((jsonDecode(raw) as Map)['body'], '第一书库慢速草稿');
      } finally {
        gate.release();
        await first.dispose(tester);
        await second.dispose(tester);
      }
    },
  );
}
