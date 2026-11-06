import 'dart:convert';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/companion_templates.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

const _openKey = ValueKey('open-custom-tone-settings');
const _customKey = ValueKey('custom-companion-tone');
const _promptKey = ValueKey('common-companion-prompt');

class _CapturedRequest extends ChatRequest {
  _CapturedRequest(this.capture);

  final void Function(List<Map<String, String>>) capture;
  bool guarded = false;

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    guarded = beforeDispatch != null;
    if (cancelled) return;
    capture([for (final message in messages) Map.of(message)]);
    yield const ChatEvent(text: '银狐仍在桥边。', usage: 7, finish: 'stop');
  }
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(393, 852);
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _mountSettingsRoute(
  WidgetTester tester,
  AiRepository repository,
  int book,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: FilledButton(
              key: _openKey,
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => CompanionSettingsPage(
                    repository: repository,
                    bookId: book,
                  ),
                ),
              ),
              child: const Text('打开本书设置'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openSettings(WidgetTester tester) async {
  await tester.tap(find.byKey(_openKey));
  await settleDatabase(tester);
  expect(find.byType(CompanionSettingsPage), findsOneWidget);
}

Finder _toneChip(String text) => find.widgetWithText(ChoiceChip, text);

// Settings are a lazy list. After a save validation error or editing the
// custom field, a target may lie above OR below the currently mounted children.
// Move the real outer list in both directions; do not alter widget state or
// weaken the field/save/request assertions below.
Future<void> _revealSetting(
  WidgetTester tester,
  Finder control, {
  double delta = 160,
}) async {
  final scrollable = find
      .descendant(
        of: find.byType(CompanionSettingsPage),
        matching: find.byType(Scrollable),
      )
      .first;
  for (final direction in [delta, -delta]) {
    for (var step = 0; step < 40; step++) {
      if (control.evaluate().isNotEmpty) {
        await Scrollable.ensureVisible(tester.element(control), alignment: .5);
        await tester.pumpAndSettle();
        if (control.hitTestable().evaluate().length == 1) return;
      }
      final position = tester.state<ScrollableState>(scrollable).position;
      final before = position.pixels;
      // Start in the ListView's padding. A long multiline TextField consumes
      // drags at the viewport centre even while unfocused.
      final viewport = tester.getRect(scrollable);
      await tester.dragFrom(
        Offset(viewport.left + 5, viewport.center.dy),
        Offset(0, -direction),
      );
      await tester.pumpAndSettle();
      if ((position.pixels - before).abs() < .5) break;
    }
  }
  expect(control.hitTestable(), findsOneWidget);
}

Future<void> _tapControl(WidgetTester tester, Finder control) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
  await _revealSetting(tester, control);
  await tester.tap(control);
  await tester.pumpAndSettle();
}

Future<void> _saveAndReopen(WidgetTester tester) async {
  await _tapControl(tester, find.text('保存本书设置'));
  await settleDatabase(tester);
  expect(find.byType(CompanionSettingsPage), findsNothing);
  expect(find.byKey(_openKey), findsOneWidget);
  await _openSettings(tester);
}

Future<void> _expectNoWork(ReaderStore store) async {
  expect((await store.usageTotals()).attempts, 0);
  for (final table in ['analysis_jobs', 'reports', 'ai_explanations']) {
    final count =
        (await store.customSelect('SELECT COUNT(*) n FROM $table').getSingle())
            .read<int>('n');
    expect(count, 0, reason: table);
  }
}

void main() {
  testWidgets(
    'custom tone survives a real save and reopen and reaches guarded strict requests',
    (tester) async {
      _phone(tester);
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repository = AiRepository(store);
      const readText = '银狐站在桥边。';
      const unreadText = '未读的秘密结局。';
      const prompt = '关注人物已经说出的动机。';
      const tone = '耐心、简明，用航海故事的口吻。\n只讨论已有原文，不补写未来事件。';
      final book = await store.addBook('自定义语气', '/synthetic.txt');
      await store.addBlocks(book, [
        const TextBlock(0, 0, '$readText$unreadText'),
      ]);
      await store.setState(book, 'ready');
      await store.markRead(book, [const SourceRange(0, readText.length)]);
      await repository.saveProfile(
        const ApiProfile(
          id: 'tone',
          name: '离线捕获接口',
          baseUrl: 'https://example.invalid',
          model: 'synthetic',
          isDefault: true,
          retries: 0,
        ),
      );
      await repository.saveSettings(
        book,
        const CompanionSettings(profileId: 'tone', prompt: prompt),
      );
      CompanionSession? session;
      try {
        await _mountSettingsRoute(tester, repository, book);
        await _openSettings(tester);
        await _revealSetting(tester, _toneChip('轻松朋友'));
        expect(tester.widget<ChoiceChip>(_toneChip('轻松朋友')).selected, true);
        await _tapControl(tester, _toneChip('自定义'));
        final custom = find.byKey(_customKey);
        await _revealSetting(tester, custom);
        await tester.enterText(custom, tone);
        await _saveAndReopen(tester);
        await _revealSetting(tester, custom);
        expect(tester.widget<ChoiceChip>(_toneChip('自定义')).selected, true);
        expect(tester.widget<TextField>(custom).controller!.text, tone);
        await _revealSetting(tester, find.byKey(_promptKey));
        expect(
          tester.widget<TextField>(find.byKey(_promptKey)).controller!.text,
          prompt,
        );
        await _revealSetting(
          tester,
          find.byKey(const ValueKey('strict-spoilers')),
          delta: -200,
        );
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(const ValueKey('strict-spoilers')),
              )
              .value,
          true,
        );

        await tester.runAsync(() async {
          final saved = await repository.settings(book);
          expect(saved.tone, tone);
          expect(saved.prompt, prompt);
          expect(saved.strict, true);
          await _expectNoWork(store);
          final sent = <List<Map<String, String>>>[];
          final requests = <_CapturedRequest>[];
          final source = await store.selection(book, 0, readText.length);
          session = CompanionSession(
            repository,
            MemoryVault()..values['tone'] = 'not-a-real-key',
            scopeCheck: (selection, _) async =>
                selection.bookId == book &&
                coversRange(
                  await store.readRanges(book, selection.start, selection.end),
                  SourceRange(selection.start, selection.end),
                ),
            requestFactory: () {
              final request = _CapturedRequest(sent.add);
              requests.add(request);
              return request;
            },
          );
          await session!.explain(source, saved);
          expect(requests, hasLength(1));
          expect(requests.single.guarded, true);
          expect(sent, hasLength(1));
          final messages = sent.single;
          expect(messages.first['content'], contains('语气$tone'));
          expect(messages.first['content'], contains('严格防剧透'));
          expect(messages.first['content'], contains('不补齐未显示的句子'));
          final user = jsonDecode(messages.last['content']!) as Map;
          expect(user['偏好'], prompt);
          expect(user['选文'], readText);
          expect(user['来源'], '书籍 $book [0, ${readText.length})');
          expect(jsonEncode(messages), isNot(contains(unreadText)));
          expect(session!.current!.source.start, 0);
          expect(session!.current!.source.end, readText.length);
          expect(session!.current!.status, 'complete');

          final unread = await store.selection(
            book,
            readText.length,
            readText.length + unreadText.length,
          );
          await expectLater(session!.explain(unread, saved), throwsStateError);
          expect(sent, hasLength(1));
          expect((await store.usageTotals()).attempts, 1);
          expect(await repository.history(book), hasLength(1));
          expect(
            await store.readRanges(
              book,
              0,
              readText.length + unreadText.length,
            ),
            [const SourceRange(0, readText.length)],
          );
        });
        expect(tester.takeException(), isNull);
      } finally {
        session?.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );

  testWidgets(
    'legacy custom tone loads in full and switching presets retains its edited draft',
    (tester) async {
      _phone(tester);
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repository = AiRepository(store);
      final book = await store.addBook('旧版语气', '/legacy.txt');
      final legacyTone = '  ${'旧语气' * 180}  ';
      const prompt = '共同偏好仍然独立';
      const draft = '温和但直接，先说清楚，再讨论细节。';
      await repository.saveSettings(
        book,
        CompanionSettings(tone: legacyTone, prompt: prompt),
      );
      try {
        await _mountSettingsRoute(tester, repository, book);
        await _openSettings(tester);
        final custom = find.byKey(_customKey);
        await _revealSetting(tester, custom);
        expect(tester.widget<ChoiceChip>(_toneChip('自定义')).selected, true);
        final field = tester.widget<TextField>(custom);
        expect(field.controller!.text, legacyTone);
        expect(field.maxLength, 500);
        expect(field.maxLengthEnforcement, MaxLengthEnforcement.none);
        await _tapControl(tester, find.text('保存本书设置'));
        expect(find.byType(CompanionSettingsPage), findsOneWidget);
        await _revealSetting(tester, custom, delta: -100);
        expect(
          tester.widget<TextField>(custom).decoration!.errorText,
          '自定义语气最多 500 个字符',
        );
        expect(tester.widget<TextField>(custom).controller!.text, legacyTone);
        await tester.runAsync(() async {
          expect((await repository.settings(book)).tone, legacyTone);
          await _expectNoWork(store);
        });
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        await tester.enterText(custom, draft);
        await _tapControl(tester, _toneChip('客观讲解'));
        expect(tester.widget<ChoiceChip>(_toneChip('客观讲解')).selected, true);
        expect(find.byKey(_customKey), findsNothing);
        await _tapControl(tester, _toneChip('自定义'));
        await _revealSetting(tester, custom);
        expect(tester.widget<TextField>(custom).controller!.text, draft);
        await _saveAndReopen(tester);
        await _revealSetting(tester, custom);
        expect(tester.widget<ChoiceChip>(_toneChip('自定义')).selected, true);
        expect(tester.widget<TextField>(custom).controller!.text, draft);
        await tester.runAsync(() async {
          final saved = await repository.settings(book);
          expect(saved.tone, draft);
          expect(saved.prompt, prompt);
          expect(saved.strict, true);
          expect(await repository.profiles(), isEmpty);
          await _expectNoWork(store);
        });
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );

  testWidgets(
    'blank and oversized custom tone block both book save and template navigation',
    (tester) async {
      _phone(tester);
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repository = AiRepository(store);
      final book = await store.addBook('语气校验', '/invalid-tone.txt');
      const original = CompanionSettings(prompt: '不能被无效语气覆盖');
      await repository.saveSettings(book, original);
      try {
        await _mountSettingsRoute(tester, repository, book);
        await _openSettings(tester);
        await _tapControl(tester, _toneChip('自定义'));
        for (final invalid in [
          (' \n ', '请填写自定义语气'),
          ('字' * 501, '自定义语气最多 500 个字符'),
        ]) {
          final custom = find.byKey(_customKey);
          await _revealSetting(tester, custom, delta: -100);
          await tester.enterText(custom, invalid.$1);
          expect(tester.widget<TextField>(custom).controller!.text, invalid.$1);
          for (final action in ['保存本书设置', '模板 / 复制到其他书']) {
            await _tapControl(tester, find.text(action));
            await settleDatabase(tester);
            expect(find.byType(CompanionSettingsPage), findsOneWidget);
            expect(find.byType(CompanionTemplatesPage), findsNothing);
            await _revealSetting(tester, custom, delta: -100);
            expect(
              tester.widget<TextField>(custom).decoration!.errorText,
              invalid.$2,
            );
            expect(find.widgetWithText(SnackBar, invalid.$2), findsOneWidget);
            await tester.runAsync(() async {
              expect(
                (await repository.settings(book)).toJson(),
                original.toJson(),
              );
              expect(await repository.profiles(), isEmpty);
              await _expectNoWork(store);
            });
            await tester.pump(const Duration(seconds: 5));
            await tester.pumpAndSettle();
          }
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );
}
