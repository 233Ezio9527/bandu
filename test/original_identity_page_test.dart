import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/original_identity.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/original_identity_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/real_ui_wait.dart';

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'explicit old-file check preserves records at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final parent = Directory('D:/codex-toolchains/temp/bandu');
          final root = (await tester.runAsync(() async {
            await parent.create(recursive: true);
            return parent.createTemp('identity-ui-v043-');
          }))!;
          final originals = Directory('${root.path}/originals');
          final store = ReaderStore.forTest(NativeDatabase.memory());
          try {
            late int book;
            late String path;
            await tester.runAsync(() async {
              final first = await BookImportJob(
                store,
                originals,
              ).run('旧文本.txt', Stream.value(utf8.encode('银狐等候。')));
              expect(first.status, BookImportStatus.imported);
              book = first.bookId!;
              path = (await store.books()).single.path;
              final pdfSource = File('${originals.path}/legacy.pdf');
              await pdfSource.writeAsString('%PDF synthetic');
              final pdf = await store.addBook(
                '旧 PDF',
                pdfSource.path,
                kind: 'pdf',
              );
              await store.setState(pdf, 'ready');
              await store.customStatement('DELETE FROM original_fingerprints');
              await store.saveQuote(await store.selection(book, 0, 2));
              await store.saveReadingState(
                book,
                const ReadingState(offset: 2, fontSize: 22),
              );
            });
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(platform: platform),
                home: OriginalIdentityPage(store: store, originals: originals),
              ),
            );
            expect(await store.originalFingerprint(book), isNull);
            await tester.tap(find.text('开始核对'));
            await waitForRealUi(tester, () {
              final status = find.byKey(
                const ValueKey('original-identity-status'),
              );
              return status.evaluate().isNotEmpty &&
                  (tester.widget<Text>(status).data?.contains('本轮核对完成') ??
                      false) &&
                  find.byType(LinearProgressIndicator).evaluate().isEmpty;
            });
            expect(await store.originalFingerprint(book), isNotNull);
            expect((await store.quotes(book)).single.text, '银狐');
            expect((await store.readingState(book)).offset, 2);
            expect(
              await tester.runAsync(() => File(path).readAsString()),
              '银狐等候。',
            );
            expect((await store.usageTotals()).attempts, 0);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox());
            await tester.runAsync(store.close);
            if (!p.isWithin(parent.path, root.path) ||
                !p.basename(root.path).startsWith('identity-ui-v043-')) {
              throw StateError('Unexpected fixture');
            }
            await tester.runAsync(() => root.delete(recursive: true));
          }
        },
        variant: TargetPlatformVariant.only(platform),
      );
    }
    for (final pause in ['button', 'background']) {
      testWidgets(
        '$pause follows platform pause rules without auto-resume on $platform',
        (tester) async {
          final store = ReaderStore.forTest(NativeDatabase.memory());
          final gate = Completer<void>();
          var calls = 0;
          Future<int> verify({
            bool Function()? cancelled,
            void Function(OriginalIdentityProgress)? onProgress,
            void Function(OriginalIdentityIssue)? onUnavailable,
          }) async {
            calls++;
            onProgress?.call(
              const OriginalIdentityProgress(0, 1, '合成核对', 1, 2),
            );
            if (calls == 1) await gate.future;
            if (cancelled?.call() == true) throw ImportCancelled();
            onProgress?.call(
              const OriginalIdentityProgress(1, 1, '合成核对', 0, 0),
            );
            return 0;
          }

          try {
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(platform: platform),
                home: OriginalIdentityPage(
                  store: store,
                  originals: Directory(
                    'D:/codex-toolchains/temp/bandu/unused-originals',
                  ),
                  verifyLegacy: verify,
                ),
              ),
            );
            await tester.tap(find.text('开始核对'));
            await waitForRealUi(tester, () => calls == 1);
            if (pause == 'background') {
              tester.binding.handleAppLifecycleStateChanged(
                AppLifecycleState.paused,
              );
            } else {
              await tester.tap(find.text('暂停核对'));
            }
            gate.complete();
            if (pause == 'background') {
              tester.binding.handleAppLifecycleStateChanged(
                AppLifecycleState.resumed,
              );
            }
            final shouldPause =
                pause == 'button' || platform == TargetPlatform.android;
            if (shouldPause) {
              await waitForRealUi(
                tester,
                () => find.text('继续核对').evaluate().isNotEmpty,
              );
              await tester.pump(const Duration(milliseconds: 500));
              expect(calls, 1);
              await tester.tap(find.text('继续核对'));
              await waitForRealUi(
                tester,
                () =>
                    calls == 2 &&
                    find.byType(LinearProgressIndicator).evaluate().isEmpty,
              );
            } else {
              await waitForRealUi(
                tester,
                () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
              );
              expect(calls, 1);
              expect(find.text('继续核对'), findsNothing);
            }
            expect(tester.takeException(), isNull);
          } finally {
            if (!gate.isCompleted) gate.complete();
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
            await tester.pumpWidget(const SizedBox());
            await store.close();
          }
        },
        variant: TargetPlatformVariant.only(platform),
      );
    }
  }
}
