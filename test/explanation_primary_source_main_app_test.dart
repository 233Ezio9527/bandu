import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/book_versions_page.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

const _profile = ApiProfile(
  id: 'primary-source-main',
  name: '离线出处流程',
  baseUrl: 'https://example.invalid',
  model: 'synthetic',
  retries: 0,
);

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'synthetic-local-key';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.dispatched, {this.finish});
  final void Function(List<Map<String, String>>) dispatched;
  final Future<void>? finish;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    expect(beforeDispatch, isNotNull);
    await beforeDispatch!();
    if (cancelled) return;
    dispatched([for (final message in messages) Map.of(message)]);
    yield const ChatEvent(text: '当前原文的离线回答。');
    if (finish != null) await finish;
    if (cancelled) return;
    yield const ChatEvent(text: '推测仍需原文核对。', usage: 17, finish: 'stop');
  }
}

Future<T> _database<T>(WidgetTester tester, Future<T> Function() read) async {
  T? result;
  Object? failure;
  StackTrace? stack;
  var finished = false;
  final future = read();
  future.then(
    (value) {
      result = value;
      finished = true;
    },
    onError: (Object error, StackTrace trace) {
      failure = error;
      stack = trace;
      finished = true;
    },
  );
  await waitForRealUi(tester, () => finished);
  if (failure != null) Error.throwWithStackTrace(failure!, stack!);
  return result as T;
}

void main() {
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final removeSource in [false, true]) {
      testWidgets(
        'actual no-recall explanation source ${removeSource ? 'rejects removed original' : 'jumps and returns after chapter movement'} $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(1280, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final root = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('bandu-primary-source-main-'),
          ))!;
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final body = List.generate(
            3,
            (chapter) =>
                '第${chapter + 1}章 河岸\n${List.generate(60, (line) => '第$line段🦊银狐沿着河岸前行，等待桥边的旅人。').join('\n\n')}\n\n',
          ).join();
          final ids = (await tester.runAsync(() async {
            final originals = Directory('${root.path}/originals');
            final old = await BookImportJob(
              store,
              originals,
            ).run('出处阅读.txt', Stream.value(utf8.encode(body)));
            expect(old.status, BookImportStatus.imported, reason: old.error);
            var latest = old.bookId!;
            if (removeSource) {
              final next = await BookImportJob(store, originals).run(
                '出处阅读.txt',
                Stream.value(utf8.encode('新增序言。\n$body')),
                updateBookId: old.bookId,
              );
              expect(next.updated, true, reason: next.error);
              latest = next.bookId!;
            }
            final repository = AiRepository(store);
            await repository.saveProfile(_profile);
            await repository.saveSettings(
              old.bookId!,
              CompanionSettings(
                profileId: _profile.id,
                strict: false,
                recall: false,
              ),
            );
            await store.saveAnalysisOptions(old.bookId!, 'none', '');
            await store.saveAnalysisOptions(latest, 'none', '');
            return (old.bookId!, latest);
          }))!;
          final calls = <List<Map<String, String>>>[];
          final finish = removeSource ? null : Completer<void>();
          _Request? request;
          ContinuousReader? reader() =>
              find.byType(ContinuousReader).evaluate().length == 1
              ? tester.widget<ContinuousReader>(find.byType(ContinuousReader))
              : null;
          Future<void> click(Finder control) async {
            await tester.ensureVisible(control);
            await tester.pumpAndSettle();
            expect(control.hitTestable(), findsOneWidget);
            await tester.tap(control);
          }

          try {
            await tester.pumpWidget(
              BanduApp(
                store: store,
                library: Directory('${root.path}/originals'),
                container: root,
                vault: _Vault(),
                requestFactory: () =>
                    request = _Request(calls.add, finish: finish?.future),
              ),
            );
            final open = find.byKey(ValueKey('shelf-open-${ids.$2}'));
            await waitForRealUi(tester, () => open.evaluate().isNotEmpty);
            await click(open);
            await waitForRealUi(tester, () => reader()?.bookId == ids.$2);
            if (removeSource) {
              await click(find.byTooltip('更多'));
              await tester.pumpAndSettle();
              await click(find.text('原文版本'));
              await waitForRealUi(
                tester,
                () => find.byType(BookVersionsPage).evaluate().isNotEmpty,
              );
              final version = find.byKey(ValueKey('source-version-${ids.$1}'));
              await waitForRealUi(tester, () => version.evaluate().isNotEmpty);
              await click(version);
              await waitForRealUi(tester, () => reader()?.bookId == ids.$1);
            }
            await tester.pumpAndSettle();
            expect(reader()!.chapter.ordinal, 0);
            expect(calls, isEmpty);
            await click(find.byKey(const ValueKey('explain-visible')));
            await waitForRealUi(
              tester,
              () =>
                  calls.length == 1 &&
                  find.byType(ExplanationView).evaluate().isNotEmpty,
            );
            AiExplanation? answer;
            if (!removeSource) {
              await waitForRealUi(tester, () {
                final live = tester
                    .widget<ExplanationView>(find.byType(ExplanationView))
                    .value;
                return live.status == 'running' && live.content.isNotEmpty;
              });
              answer = tester
                  .widget<ExplanationView>(find.byType(ExplanationView))
                  .value;
            } else {
              for (var attempt = 0; attempt < 50; attempt++) {
                final values = await _database(
                  tester,
                  () => AiRepository(store).history(ids.$1),
                );
                if (values.isNotEmpty && values.first.status == 'complete') {
                  answer = values.first;
                  break;
                }
              }
            }
            expect(answer, isNotNull);
            final value = answer!;
            expect(value.recallSources, isEmpty);
            expect(value.source.bookId, ids.$1);
            expect(
              value.source.text,
              body.substring(value.source.start, value.source.end),
            );
            expect(
              jsonDecode(calls.single.last['content']!)['选文'],
              value.source.displayText,
            );
            final source = find.byKey(
              ValueKey(('explanation-primary-source', value.id)),
            );
            await waitForRealUi(tester, () => source.evaluate().isNotEmpty);
            await click(find.byTooltip('下一章'));
            await waitForRealUi(tester, () => reader()?.chapter.ordinal == 1);
            await tester.pumpAndSettle();
            final previousOffset = reader()!.targetOffset;
            final back = find.byKey(const ValueKey('return-reader-navigation'));
            expect(back, findsNothing);
            final previousPosition = find.byKey(
              const ValueKey('explanation-previous-position'),
            );
            await waitForRealUi(
              tester,
              () => previousPosition.evaluate().isNotEmpty,
            );
            if (!removeSource) {
              final live = tester
                  .widget<ExplanationView>(find.byType(ExplanationView))
                  .value;
              expect(live.status, 'running');
              expect(live.source.bookId, value.source.bookId);
              expect(live.source.start, value.source.start);
              expect(live.source.end, value.source.end);
              expect(request!.cancelled, false);
              expect(calls, hasLength(1));
              finish!.complete();
              await waitForRealUi(
                tester,
                () =>
                    tester
                        .widget<ExplanationView>(find.byType(ExplanationView))
                        .value
                        .status ==
                    'complete',
              );
            }
            if (removeSource) {
              await tester.ensureVisible(source);
              await tester.pumpAndSettle();
              // Let the legitimate stable-read/position writes finish first.
              // Freeze widget time during the external cleanup transaction so
              // this tests a removed-source click, not an intentionally stale
              // preview caused by advancing the dwell clock during its scan.
              await tester.pump(const Duration(seconds: 3));
              await settleDatabase(tester);
              final storedBeforeRemoval = await _database(
                tester,
                () => store.readingState(ids.$1),
              );
              final removed = await tester.runAsync(() async {
                final cleanup = SourceCleanup(store, root);
                await cleanup.commit(await cleanup.inspect(ids.$1));
                return store.sourceRemoved(ids.$1);
              });
              expect(removed, true);
              // The stale mounted control is deliberately exercised. Main must
              // independently reject its now-unavailable source before navigation.
              expect(source.hitTestable(), findsOneWidget);
              await tester.tap(source);
              // The actual removal subscription closes the unavailable old
              // reader. The just-mounted stale action cannot reopen it or
              // silently redirect its source to the current version.
              await waitForRealUi(
                tester,
                () =>
                    reader() == null &&
                    find
                        .text('正在查看的旧原文已手动清理；阅读记录和引用保留，请选择可用版本。')
                        .evaluate()
                        .isNotEmpty,
              );
              expect(source, findsNothing);
              expect(find.byType(ContinuousReader), findsNothing);
              expect(
                (await _database(
                  tester,
                  () => store.readingState(ids.$1),
                )).offset,
                storedBeforeRemoval.offset,
              );
              expect(back, findsNothing);
              expect(
                (await _database(
                  tester,
                  () => AiRepository(store).byId(value.id),
                ))!.content,
                value.content,
              );
            } else {
              await click(source);
              await waitForRealUi(
                tester,
                () =>
                    reader()?.chapter.ordinal == 0 &&
                    reader()?.targetOffset == value.source.start &&
                    back.evaluate().isNotEmpty,
              );
              expect(reader()!.highlight!.start, value.source.start);
              expect(reader()!.highlight!.end, value.source.end);
              expect(reader()!.highlight!.text, value.source.text);
              await waitForRealUi(
                tester,
                () => previousPosition.evaluate().isEmpty,
              );
              await click(back);
              await waitForRealUi(
                tester,
                () =>
                    reader()?.chapter.ordinal == 1 &&
                    reader()?.targetOffset == previousOffset &&
                    back.evaluate().isEmpty,
              );
            }
            expect(
              calls,
              hasLength(1),
              reason: 'Source navigation, return and rejected stale action never request AI',
            );
            expect((await _database(tester, store.usageTotals)).attempts, 1);
            expect(
              (await _database(tester, store.usageTotals)).reportedTokens,
              17,
            );
            expect(tester.takeException(), isNull);
          } finally {
            if (finish != null && !finish.isCompleted) finish.complete();
            await tester.pumpWidget(const SizedBox.shrink());
            await closeTestStore(tester, store);
            await tester.runAsync(() async {
              expect(
                root.parent.absolute.path,
                Directory.systemTemp.absolute.path,
              );
              expect(
                root.uri.pathSegments.where((part) => part.isNotEmpty).last,
                startsWith('bandu-primary-source-main-'),
              );
              await root.delete(recursive: true);
            });
          }
        },
        variant: TargetPlatformVariant({platform}),
      );
    }
  }
}
