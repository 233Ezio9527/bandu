import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

class _Vault implements KeyVault {
  Completer<void>? entered, release;
  @override
  Future<String?> read(String id) async {
    entered?.complete();
    if (release != null) await release!.future;
    return 'test-only';
  }

  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.onCall, {this.fail = false});
  final void Function() onCall;
  final bool fail;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    onCall();
    if (fail) {
      yield const ChatEvent(text: '失败前的部分输出');
      throw const ChatFailure('模拟中断');
    }
    yield const ChatEvent(text: '模拟解释', finish: 'stop');
  }
}

const _profile = ApiProfile(
  id: 'test',
  name: '模拟接口',
  baseUrl: 'https://example.com',
  model: 'test',
  isDefault: true,
);
void main() {
  testWidgets(
    'explicit resume can retry a failed automatic request, then success deduplicates',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repo = AiRepository(store);
      var calls = 0;
      final book = await store.addBook('失败后继续', 'source.txt');
      await store.addBlocks(book, [TextBlock(0, 0, '石桥边有人读信。\n\n' * 60)]);
      await store.setState(book, 'ready');
      await repo.saveProfile(_profile);
      await repo.saveSettings(
        book,
        const CompanionSettings(profileId: 'test', recall: false),
      );
      await ShelfRepository(store, Directory.systemTemp).saveExperience(
        book,
        const ReaderExperience(autoEnabled: true, delaySeconds: 5),
      );
      await tester.pumpWidget(
        BanduApp(
          store: store,
          library: Directory.systemTemp,
          vault: _Vault(),
          requestFactory: () => _Request(() => calls++, fail: calls == 0),
        ),
      );
      await settleDatabase(tester);
      await tester.tap(find.text('失败后继续'));
      for (
        var i = 0;
        i < 15 && find.byType(EpubSurface).evaluate().isEmpty;
        i++
      ) {
        await settleDatabase(tester);
      }
      await tester.pump(const Duration(seconds: 8));
      await tester.tap(find.byTooltip('继续自动伴读'));
      await tester.pump(const Duration(seconds: 6));
      await settleDatabase(tester);
      expect(calls, 1);
      expect((await repo.history(book)).single.status, 'failed');
      expect(find.byTooltip('继续自动伴读'), findsOneWidget);
      await tester.tap(find.byTooltip('继续自动伴读'));
      await tester.pump(const Duration(seconds: 6));
      await settleDatabase(tester);
      expect(
        calls,
        2,
        reason: 'a failed request is not successful source credit',
      );
      expect((await repo.history(book)).first.status, 'complete');
      await tester.tap(find.byTooltip('暂停自动伴读'));
      await tester.pump();
      await tester.tap(find.byTooltip('继续自动伴读'));
      await tester.pump(const Duration(seconds: 10));
      await settleDatabase(tester);
      expect(calls, 2);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
  for (final strict in [true, false]) {
    test(
      'auto dispatch rechecks permission after asynchronous key retrieval in strict=$strict',
      () async {
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final vault = _Vault()
          ..entered = Completer<void>()
          ..release = Completer<void>();
        var permitted = true, calls = 0;
        final repo = AiRepository(store),
            session = CompanionSession(
              AiRepository(store),
              vault,
              requestFactory: () => _Request(() => calls++),
            );
        try {
          final book = await store.addBook('书', 'source.txt');
          await store.addBlocks(book, [const TextBlock(0, 0, '原文。')]);
          await repo.saveProfile(_profile);
          final source = await store.selection(book, 0, 3);
          final settings = CompanionSettings(
            profileId: 'test',
            strict: strict,
            recall: false,
          );
          final pending = session.explain(
            source,
            settings,
            canDispatch: () => permitted,
          );
          final assertion = expectLater(pending, throwsStateError);
          await vault.entered!.future;
          permitted = false;
          vault.release!.complete();
          await assertion;
          expect(calls, 0);
          expect(await repo.history(book), isEmpty);
          expect(session.busy, false);
        } finally {
          session.dispose();
          await store.close();
        }
      },
    );
  }
  test('auto dispatch rechecks after database evidence persistence and keeps failed attempt without network', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    var checks = 0, calls = 0;
    final repo = AiRepository(store),
        session = CompanionSession(
          AiRepository(store),
          _Vault(),
          requestFactory: () => _Request(() => calls++),
        );
    try {
      final book = await store.addBook('书', 'source.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '原文。')]);
      await repo.saveProfile(_profile);
      await session.explain(
        await store.selection(book, 0, 3),
        const CompanionSettings(
          profileId: 'test',
          strict: false,
          recall: false,
        ),
        canDispatch: () => checks++ == 0,
      );
      expect(checks, 2);
      expect(calls, 0);
      expect((await repo.history(book)).single.status, 'failed');
    } finally {
      session.dispose();
      await store.close();
    }
  });
  testWidgets(
    'saved auto setting opens paused, dispatches once after dwell, and background requires explicit resume',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repo = AiRepository(store);
      var calls = 0;
      final book = await store.addBook('自动伴读测试', 'source.txt');
      await store.addBlocks(book, [
        TextBlock(0, 0, List.generate(30, (i) => '第$i段，银狐在石桥边读信。\n\n').join()),
      ]);
      await store.setState(book, 'ready');
      await repo.saveProfile(_profile);
      await repo.saveSettings(
        book,
        const CompanionSettings(profileId: 'test', strict: true, recall: false),
      );
      await ShelfRepository(store, Directory.systemTemp).saveExperience(
        book,
        const ReaderExperience(autoEnabled: true, delaySeconds: 5),
      );
      await tester.pumpWidget(
        BanduApp(
          store: store,
          library: Directory.systemTemp,
          vault: _Vault(),
          requestFactory: () => _Request(() => calls++),
        ),
      );
      await settleDatabase(tester);
      await tester.tap(find.text('自动伴读测试'));
      for (
        var i = 0;
        i < 15 && find.byType(EpubSurface).evaluate().isEmpty;
        i++
      ) {
        await settleDatabase(tester);
      }
      expect(find.byType(EpubSurface), findsWidgets);
      await tester.pump(const Duration(seconds: 8));
      expect(calls, 0);
      await tester.tap(find.byTooltip('继续自动伴读'));
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 0);
      await tester.tap(find.byTooltip('面板与自动伴读'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10));
      expect(calls, 0);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 0);
      await tester.pump(const Duration(seconds: 1));
      await settleDatabase(tester);
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 20));
      await settleDatabase(tester);
      expect(calls, 1);
      await tester.tap(find.byTooltip('暂停自动伴读'));
      await tester.pump();
      await tester.tap(find.byTooltip('继续自动伴读'));
      await tester.pump(const Duration(seconds: 10));
      await settleDatabase(tester);
      expect(
        calls,
        1,
        reason: 'pause/resume must retain successful source credit',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.byTooltip('继续自动伴读'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(calls, 1);
      await tester.tap(find.byTooltip('返回书架'));
      await settleDatabase(tester);
      await tester.tap(find.text('自动伴读测试'));
      await settleDatabase(tester);
      expect(find.byTooltip('继续自动伴读'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(calls, 1);
      await repo.saveSettings(
        book,
        const CompanionSettings(
          profileId: 'test',
          strict: true,
          recall: false,
          prompt: '新的提示词',
        ),
      );
      await tester.tap(find.byTooltip('继续自动伴读'));
      await tester.pump(const Duration(seconds: 10));
      await settleDatabase(tester);
      expect(
        calls,
        1,
        reason: 'reopening/settings changes must not auto-resend',
      );
      expect((await repo.history(book)).length, 1);
      await tester.tap(find.byKey(const ValueKey('explain-visible')));
      await settleDatabase(tester);
      expect(calls, 2, reason: 'manual regeneration remains available');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
