import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/draft_write_queue.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/companion_topic.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

class _WriteTracker {
  int active = 0, peak = 0;
  final started = <(int, String)>[];
  final finished = <(int, String)>[];
}

void _libraryIsolationTests() {
  testWidgets(
    'equal topic IDs in different libraries never share pending IO or draft content',
    (tester) async {
      final first = await _Fixture.create(tester);
      final second = await _Fixture.create(tester);
      final ready = Completer<String>();
      final topic = first.roots.first.topic;
      expect(second.roots.first.topic, topic);
      first.repository.reads[topic] = [ready.future];
      try {
        await tester.pumpWidget(_app(first, route: false));
        await waitForRealUi(
          tester,
          () => first.repository.readCalls.contains(topic),
        );
        await tester.pumpWidget(_app(second, route: false));
        await waitForRealUi(tester, () => text(tester).startsWith('原草稿0'));
        await tester.enterText(input, '第二书库独立编辑');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () => second.repository.tracker.finished.isNotEmpty,
        );
        ready.complete('第一书库的晚到草稿');
        await tester.pump(const Duration(milliseconds: 100));
        expect(text(tester), '第二书库独立编辑');
        expect(
          await drain(tester, AiRepository(first.store).draft(topic)),
          '原草稿0：不能丢失🦊',
        );
        expect(
          await drain(tester, AiRepository(second.store).draft(topic)),
          '第二书库独立编辑',
        );
        expect(first.repository.tracker.started, isEmpty);
        expect(first.requests + second.requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!ready.isCompleted) ready.complete('旧草稿');
        await first.close(tester);
        await second.close(tester);
      }
    },
  );
}

class _ControlledDrafts extends AiRepository {
  _ControlledDrafts(super.store, this.tracker);
  final _WriteTracker tracker;
  final reads = <int, List<Future<String>>>{};
  final readCalls = <int>[];
  Completer<void>? firstWriteGate;
  bool failNextWrite = false;

  @override
  Future<String> draft(int topic) {
    readCalls.add(topic);
    final pending = reads[topic];
    return pending != null && pending.isNotEmpty
        ? pending.removeAt(0)
        : super.draft(topic);
  }

  @override
  Future<void> saveDraft(int topic, String body) async {
    tracker.started.add((topic, body));
    tracker.active++;
    if (tracker.active > tracker.peak) tracker.peak = tracker.active;
    try {
      final gate = firstWriteGate;
      firstWriteGate = null;
      if (gate != null) await gate.future;
      if (failNextWrite) {
        failNextWrite = false;
        throw StateError('Synthetic draft write failure');
      }
      await super.saveDraft(topic, body);
      tracker.finished.add((topic, body));
    } finally {
      tracker.active--;
    }
  }
}

class _Fixture {
  _Fixture(this.store, this.repository, this.roots, this.version);
  final ReaderStore store;
  final _ControlledDrafts repository;
  final List<AiExplanation> roots;
  final AiExplanation version;
  late final session = CompanionSession(
    repository,
    MemoryVault(),
    requestFactory: () {
      requests++;
      throw StateError('Draft operations must not create AI work');
    },
  );
  int requests = 0;

  static Future<_Fixture> create(WidgetTester tester, {File? database}) async =>
      (await tester.runAsync(() async {
        final store = database == null
            ? ReaderStore.forTest(NativeDatabase.memory())
            : ReaderStore(database);
        final repository = _ControlledDrafts(store, _WriteTracker());
        const profile = ApiProfile(
          id: 'draft',
          name: '合成接口',
          baseUrl: 'https://example.invalid',
          model: 'fixture',
        );
        const settings = CompanionSettings(profileId: 'draft', strict: false);
        final roots = <AiExplanation>[];
        for (var i = 0; i < 2; i++) {
          final book = await store.addBook('草稿来源$i', '/source-$i.txt');
          await store.addBlocks(book, [TextBlock(0, 0, '来源$i：可供保存引用的原文。')]);
          await store.setState(book, 'ready');
          final source = await store.selection(book, 0, 12);
          final row = (await repository.create(
            source,
            profile,
            settings,
          )).update(content: '合成解释$i', status: 'complete');
          await repository.save(row);
          roots.add(row);
          await AiRepository(store).saveDraft(row.topic, '原草稿$i：不能丢失🦊');
        }
        final version = (await repository.create(
          roots.first.source,
          profile,
          settings,
          parentId: roots.first.id,
        )).update(content: '同话题另一版本', status: 'complete');
        await repository.save(version);
        return _Fixture(store, repository, roots, version);
      }))!;

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (final row in roots) {
      await drain<void>(
        tester,
        DraftIoQueue.run<void>(store, 'ai:${row.topic}', () async {}),
      );
    }
    await drain<void>(
      tester,
      store.customSelect('SELECT 1').get().then((_) {}),
    );
    session.dispose();
    await closeTestStore(tester, store);
  }
}

Future<T> drain<T>(WidgetTester tester, Future<T> operation) async {
  var done = false;
  T? result;
  Object? failure;
  operation.then(
    (value) {
      result = value;
      done = true;
    },
    onError: (Object error, StackTrace _) {
      failure = error;
      done = true;
    },
  );
  await waitForRealUi(tester, () => done);
  if (failure != null) throw failure!;
  return result as T;
}

Widget _app(
  _Fixture fixture, {
  AiRepository? repository,
  AiExplanation? initial,
  bool route = true,
  Object? scope,
}) {
  Widget page() => CompanionTopicPage(
    repository: repository ?? fixture.repository,
    session: fixture.session,
    initial: initial ?? fixture.roots.first,
    scopeKey: scope,
  );
  return MaterialApp(
    home: !route
        ? page()
        : Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.push<void>(
                  context,
                  MaterialPageRoute(builder: (_) => page()),
                ),
                child: const Text('打开话题'),
              ),
            ),
          ),
  );
}

final input = find.byKey(const ValueKey('follow-up-input'));
String text(WidgetTester tester) =>
    tester.widget<TextField>(input).controller!.text;
Future<void> open(WidgetTester tester, Widget widget) async {
  await tester.pumpWidget(widget);
  await tester.tap(find.text('打开话题'));
  await waitForRealUi(tester, () => input.evaluate().isNotEmpty);
}

Future<void> back(WidgetTester tester) async {
  await tester.pageBack();
  await waitForRealUi(tester, () => input.evaluate().isEmpty);
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  _libraryIsolationTests();
  testWidgets(
    'immediate library close waits disposed topic pending writes before disconnecting SQLite',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-topic-close-'),
      ))!;
      final database = File('${root.path}/reader.sqlite');
      final fixture = await _Fixture.create(tester, database: database);
      final gate = Completer<void>(), topic = fixture.roots.first.topic;
      Future<void>? closing;
      try {
        await open(tester, _app(fixture));
        await waitForRealUi(tester, () => text(tester).startsWith('原草稿0'));
        fixture.repository.firstWriteGate = gate;
        await tester.enterText(input, '关闭前较早慢写');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () => fixture.repository.tracker.started.isNotEmpty,
        );
        await tester.enterText(input, '退出后仍须保存的最新内容');
        await tester.pumpWidget(const SizedBox.shrink());
        var closed = false;
        closing = fixture.store.close()..then((_) => closed = true);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(
          closed,
          false,
          reason: 'The queued final draft has not reached SQLite yet',
        );
        expect(identical(fixture.store.close(), closing), true);
        gate.complete();
        await drain(tester, closing);
        final persisted = (await tester.runAsync(() async {
          final db = sqlite.sqlite3.open(
            database.path,
            mode: sqlite.OpenMode.readOnly,
          );
          try {
            expect(
              db.select('PRAGMA integrity_check').single.values.single,
              'ok',
            );
            return db.select('SELECT body FROM ai_drafts WHERE topic_id=?', [
              topic,
            ]).single['body'];
          } finally {
            db.close();
          }
        }))!;
        expect(persisted, '退出后仍须保存的最新内容');
        expect(fixture.repository.tracker.finished, isNotEmpty);
        expect(fixture.repository.tracker.finished.last, (
          topic,
          '退出后仍须保存的最新内容',
        ));
        expect(fixture.requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gate.isCompleted) gate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await drain<void>(
          tester,
          DraftIoQueue.run<void>(fixture.store, 'ai:$topic', () async {}),
        );
        if (closing != null) await drain(tester, closing);
        fixture.session.dispose();
        await closeTestStore(tester, fixture.store);
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
  for (final failed in [false, true]) {
    testWidgets(
      'untouched ${failed ? 'failed' : 'pending'} topic draft survives immediate route back without empty UPSERT',
      (tester) async {
        final fixture = await _Fixture.create(tester),
            ready = Completer<String>();
        final topic = fixture.roots.first.topic;
        fixture.repository.reads[topic] = [ready.future];
        try {
          await open(tester, _app(fixture));
          await waitForRealUi(
            tester,
            () => fixture.repository.readCalls.contains(topic),
          );
          if (failed) {
            ready.completeError(StateError('Synthetic draft read failure'));
            await waitForRealUi(
              tester,
              () => find.text('草稿读取失败').evaluate().isNotEmpty,
            );
          }
          await back(tester);
          if (!ready.isCompleted) ready.complete('原草稿0：不能丢失🦊');
          await drain(tester, AiRepository(fixture.store).draft(topic));
          expect(fixture.repository.tracker.started, isEmpty);
          expect(
            await drain(tester, AiRepository(fixture.store).draft(topic)),
            '原草稿0：不能丢失🦊',
          );
          expect(
            (await drain(tester, fixture.store.usageTotals())).attempts,
            0,
          );
          expect(fixture.requests, 0);
          expect(tester.takeException(), isNull);
        } finally {
          if (!ready.isCompleted) ready.complete('原草稿0：不能丢失🦊');
          await fixture.close(tester);
        }
      },
    );
  }

  for (final replacement in ['用户的新草稿', '']) {
    testWidgets(
      'explicit edit "$replacement" wins against late old draft and is saved on quick exit',
      (tester) async {
        final fixture = await _Fixture.create(tester),
            ready = Completer<String>();
        final topic = fixture.roots.first.topic;
        fixture.repository.reads[topic] = [ready.future];
        try {
          await open(tester, _app(fixture));
          await waitForRealUi(
            tester,
            () => fixture.repository.readCalls.contains(topic),
          );
          // Explicit empty is a real deletion after typing, not the unloaded
          // controller's initial empty value.
          await tester.enterText(input, '先输入内容');
          await tester.enterText(input, replacement);
          ready.complete('旧读取结果不应覆盖新输入');
          await tester.pump(const Duration(milliseconds: 50));
          expect(text(tester), replacement);
          await back(tester);
          await waitForRealUi(
            tester,
            () => fixture.repository.tracker.finished.isNotEmpty,
          );
          expect(
            await drain(tester, AiRepository(fixture.store).draft(topic)),
            replacement,
          );
          expect(fixture.repository.tracker.finished.last, (
            topic,
            replacement,
          ));
          expect(fixture.requests, 0);
          expect(tester.takeException(), isNull);
        } finally {
          if (!ready.isCompleted) ready.complete('旧草稿');
          await fixture.close(tester);
        }
      },
    );
  }

  testWidgets(
    'slow debounced save and newer exit save remain serialized and end with newest text',
    (tester) async {
      final fixture = await _Fixture.create(tester), gate = Completer<void>();
      final topic = fixture.roots.first.topic;
      try {
        await open(tester, _app(fixture));
        await waitForRealUi(tester, () => text(tester).startsWith('原草稿0'));
        fixture.repository.firstWriteGate = gate;
        await tester.enterText(input, '较早内容');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () => fixture.repository.tracker.started.isNotEmpty,
        );
        await tester.enterText(input, '退出时的最新内容');
        await tester.pump(const Duration(milliseconds: 600));
        expect(fixture.repository.tracker.started, [(topic, '较早内容')]);
        await back(tester);
        gate.complete();
        await waitForRealUi(
          tester,
          () => fixture.repository.tracker.finished.any(
            (v) => v.$2 == '退出时的最新内容',
          ),
        );
        expect(
          await drain(tester, AiRepository(fixture.store).draft(topic)),
          '退出时的最新内容',
        );
        expect(fixture.repository.tracker.peak, 1);
        expect(fixture.requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gate.isCompleted) gate.complete();
        await fixture.close(tester);
      }
    },
  );

  testWidgets(
    'a reopened topic waits old route writes across repository wrappers without clobbering newly typed text',
    (tester) async {
      final fixture = await _Fixture.create(tester), gate = Completer<void>();
      final topic = fixture.roots.first.topic;
      final reopened = _ControlledDrafts(
        fixture.store,
        fixture.repository.tracker,
      );
      try {
        await open(tester, _app(fixture));
        await waitForRealUi(tester, () => text(tester).startsWith('原草稿0'));
        fixture.repository.firstWriteGate = gate;
        await tester.enterText(input, '上一页面慢写');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () => fixture.repository.tracker.started.isNotEmpty,
        );
        await back(tester);
        await open(tester, _app(fixture, repository: reopened));
        expect(reopened.readCalls, isEmpty);
        await tester.enterText(input, '新页面的新内容');
        await tester.pump(const Duration(milliseconds: 600));
        expect(fixture.repository.tracker.started, [(topic, '上一页面慢写')]);
        gate.complete();
        await waitForRealUi(
          tester,
          () =>
              fixture.repository.tracker.finished.any((v) => v.$2 == '新页面的新内容'),
        );
        expect(reopened.readCalls, [topic]);
        expect(text(tester), '新页面的新内容');
        expect(
          await drain(tester, AiRepository(fixture.store).draft(topic)),
          '新页面的新内容',
        );
        expect(fixture.repository.tracker.peak, 1);
        expect(fixture.requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!gate.isCompleted) gate.complete();
        await fixture.close(tester);
      }
    },
  );

  testWidgets(
    'a failed save does not poison the queue for a later explicit edit',
    (tester) async {
      final fixture = await _Fixture.create(tester);
      final topic = fixture.roots.first.topic;
      try {
        await open(tester, _app(fixture));
        await waitForRealUi(tester, () => text(tester).startsWith('原草稿0'));
        fixture.repository.failNextWrite = true;
        await tester.enterText(input, '故障时输入');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () => find.text('草稿保存失败，请先复制输入内容').evaluate().isNotEmpty,
        );
        expect(
          await drain(tester, AiRepository(fixture.store).draft(topic)),
          '原草稿0：不能丢失🦊',
        );
        await tester.enterText(input, '重试后最新输入');
        await back(tester);
        await waitForRealUi(
          tester,
          () => fixture.repository.tracker.finished.isNotEmpty,
        );
        expect(
          await drain(tester, AiRepository(fixture.store).draft(topic)),
          '重试后最新输入',
        );
        expect(fixture.requests, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await fixture.close(tester);
      }
    },
  );

  testWidgets(
    'topic and source changes isolate late restoration; regenerated versions keep the same topic draft',
    (tester) async {
      final fixture = await _Fixture.create(tester),
          ready = Completer<String>();
      final first = fixture.roots.first, other = fixture.roots.last;
      fixture.repository.reads[first.topic] = [ready.future];
      try {
        await tester.pumpWidget(_app(fixture, route: false));
        await waitForRealUi(
          tester,
          () => fixture.repository.readCalls.contains(first.topic),
        );
        await tester.enterText(input, '第一来源的手工输入');
        final state = tester.state(find.byType(CompanionTopicPage));
        await tester.pumpWidget(
          _app(
            fixture,
            initial: fixture.version,
            route: false,
            scope: 'new-visible-scope',
          ),
        );
        expect(fixture.version.topic, first.topic);
        expect(tester.state(find.byType(CompanionTopicPage)), same(state));
        expect(text(tester), '第一来源的手工输入');
        await tester.pumpWidget(_app(fixture, initial: other, route: false));
        await waitForRealUi(tester, () => text(tester).startsWith('原草稿1'));
        await tester.enterText(input, '第二来源的手工输入');
        ready.complete('第一来源的晚到读取');
        await tester.pump(const Duration(milliseconds: 600));
        await waitForRealUi(
          tester,
          () =>
              fixture.repository.tracker.finished.any(
                (v) => v.$1 == first.topic,
              ) &&
              fixture.repository.tracker.finished.any(
                (v) => v.$1 == other.topic,
              ),
        );
        expect(text(tester), '第二来源的手工输入');
        expect(
          await drain(tester, AiRepository(fixture.store).draft(first.topic)),
          '第一来源的手工输入',
        );
        expect(
          await drain(tester, AiRepository(fixture.store).draft(other.topic)),
          '第二来源的手工输入',
        );
        expect(fixture.requests, 0);
        expect((await drain(tester, fixture.store.usageTotals())).attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        if (!ready.isCompleted) ready.complete('旧草稿');
        await fixture.close(tester);
      }
    },
  );
}
