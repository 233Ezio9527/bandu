import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'offline-fixture-key';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _CapturedRequest extends ChatRequest {
  _CapturedRequest(this.calls);
  final List<List<Map<String, String>>> calls;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    calls.add([for (final message in messages) Map.of(message)]);
    yield const ChatEvent(text: '离线模拟解释。', finish: 'stop');
  }
}

const _profile = ApiProfile(
  id: 'sentence-fixture',
  name: '离线句子测试',
  baseUrl: 'https://example.com',
  model: 'fixture',
  isDefault: true,
);

class _App {
  _App(this.store, this.book, this.body, this.calls);
  final ReaderStore store;
  final int book;
  final String body;
  final List<List<Map<String, String>>> calls;
  AiRepository get repository => AiRepository(store);

  SourceRange visible(WidgetTester tester) {
    final reader = tester.widget<ContinuousReader>(
      find.byType(ContinuousReader),
    );
    final viewport = tester.getRect(
      find.byKey(const ValueKey('chapter-scroll')),
    );
    final covered = reader.occlusions?.call() ?? const <Rect>[];
    final ranges = mergeRanges(
      tester
          .stateList<EpubSurfaceState>(find.byType(EpubSurface))
          .expand(
            (surface) => surface.visibleRanges(viewport, occlusions: covered),
          ),
    );
    expect(ranges, isNotEmpty);
    return ranges.first;
  }

  Map<String, dynamic> get sentSource =>
      jsonDecode(calls.single.lastWhere((m) => m['role'] == 'user')['content']!)
          as Map<String, dynamic>;

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await store.close();
  }
}

Future<_App> _open(WidgetTester tester, {required bool strict}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final store = ReaderStore.forTest(NativeDatabase.memory());
  final repo = AiRepository(store);
  final calls = <List<Map<String, String>>>[];
  // One long paragraph with frequent sentence terminals. The viewport must
  // stop inside a sentence, whose terminator is within the bounded suffix.
  final sentence = '银狐望着桥边的旅人${'河岸的风吹过树梢' * 19}缓缓点头。';
  final body = sentence * 30;
  final book = await store.addBook('本屏句子补全', 'synthetic-sentence.txt');
  await store.addBlocks(book, [TextBlock(0, 0, body)]);
  await store.setState(book, 'ready');
  await repo.saveProfile(_profile);
  await repo.saveSettings(
    book,
    CompanionSettings(profileId: _profile.id, strict: strict, recall: false),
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
      requestFactory: () => _CapturedRequest(calls),
    ),
  );
  final app = _App(store, book, body, calls);
  addTearDown(() => app.close(tester));
  await settleDatabase(tester);
  await tester.tap(find.text('本屏句子补全'));
  for (var i = 0; i < 15 && find.byType(EpubSurface).evaluate().isEmpty; i++) {
    await settleDatabase(tester);
  }
  expect(find.byType(ContinuousReader), findsOneWidget);
  await tester.pump(const Duration(seconds: 3));
  await settleDatabase(tester);
  expect(calls, isEmpty, reason: 'saved automatic preference opens paused');
  return app;
}

void main() {
  for (final strict in [false, true]) {
    for (final automatic in [false, true]) {
      testWidgets(
        '${automatic ? 'automatic' : 'manual current-screen'} uses exact visible source with strict=$strict and only ordinary mode completes the last sentence',
        (tester) async {
          final app = await _open(tester, strict: strict);
          final visible = app.visible(tester);
          expect(visible.end, lessThan(app.body.length));
          expect(
            app.body[visible.end - 1],
            isNot('。'),
            reason: 'this fixture must exercise a genuinely clipped sentence',
          );
          final completedEnd = app.body.indexOf('。', visible.end) + 1;
          expect(completedEnd, greaterThan(visible.end));
          expect(completedEnd - visible.end, lessThanOrEqualTo(512));
          final expectedEnd = strict ? visible.end : completedEnd;
          if (automatic) {
            await tester.tap(find.byTooltip('继续自动伴读'));
            await tester.pump(const Duration(seconds: 6));
          } else {
            await tester.tap(find.byKey(const ValueKey('explain-visible')));
          }
          await settleDatabase(tester);
          expect(app.calls, hasLength(1));
          final explanation = (await app.repository.history(app.book)).single;
          expect(explanation.status, 'complete');
          expect(explanation.source.start, visible.start);
          expect(explanation.source.end, expectedEnd);
          expect(
            explanation.source.text,
            app.body.substring(visible.start, expectedEnd),
          );
          expect(
            app.sentSource['来源'],
            '书籍 ${app.book} [${visible.start}, $expectedEnd)',
          );
          expect(app.sentSource['选文'], explanation.source.text);
          if (!strict) {
            expect(explanation.source.end, greaterThan(visible.end));
            expect(explanation.source.text.endsWith('。'), true);
          }
          if (automatic) {
            await tester.tap(find.byTooltip('暂停自动伴读'));
            await tester.pump();
          }
          await tester.tap(find.byTooltip('继续自动伴读'));
          await tester.pump(const Duration(seconds: 12));
          await settleDatabase(tester);
          expect(
            app.calls,
            hasLength(1),
            reason:
                'completing a sentence must preserve automatic deduplication',
          );
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.windows,
        }),
      );
    }
  }
  testWidgets(
    'explicit ordinary-mode pointer selection is sent without sentence expansion',
    (tester) async {
      final app = await _open(tester, strict: false);
      final surface = tester.state<EpubSurfaceState>(
        find.byType(EpubSurface).first,
      );
      const start = 3, end = 18;
      final a = surface.pointForSource(start), z = surface.pointForSource(end);
      expect(a, isNotNull);
      expect(z, isNotNull);
      final gesture = await tester.startGesture(
        a! + const Offset(0, 10),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 40));
      await gesture.moveTo(z! + const Offset(0, 10));
      await tester.pump();
      await gesture.up();
      await settleDatabase(tester);
      expect(find.text('原文 [$start, $end)'), findsOneWidget);
      await tester.tap(find.text('解释选文'));
      await settleDatabase(tester);
      expect(app.calls, hasLength(1));
      final explanation = (await app.repository.history(app.book)).single;
      expect(explanation.source.start, start);
      expect(explanation.source.end, end);
      expect(explanation.source.text, app.body.substring(start, end));
      expect(app.sentSource['来源'], '书籍 ${app.book} [$start, $end)');
      expect(app.sentSource['选文'], app.body.substring(start, end));
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );
}
