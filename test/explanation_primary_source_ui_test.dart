import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/data/source_versions.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

const _profile = ApiProfile(
  id: 'source-ui',
  name: '离线出处',
  baseUrl: 'https://example.invalid',
  model: 'fixture',
);

AiExplanation _answer() {
  const raw = '🦊银狐守在桥边。';
  return AiExplanation(
    id: 7,
    source: SourceSelection(11, 4096, 4096 + raw.length, raw),
    profile: _profile,
    settings: const CompanionSettings(recall: false),
    created: DateTime(2026),
    status: 'complete',
    content: '银狐等待旅人，这是推测。',
  );
}

void main() {
  for (final size in [const Size(393, 852), const Size(1280, 800)]) {
    testWidgets(
      'primary no-recall source is clickable with exact UTF16 identity at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final answer = _answer(), navigated = <SourceSelection>[];
        expect(answer.recallSources, isEmpty);
        expect(
          answer.source.end - answer.source.start,
          answer.source.text.length,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ExplanationView(
                  value: answer,
                  canDisplay: (_) async => true,
                  onSource: navigated.add,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final source = find.byKey(
          ValueKey(('explanation-primary-source', answer.id)),
        );
        expect(source.hitTestable(), findsOneWidget);
        await tester.tap(source);
        expect(navigated, [same(answer.source)]);
        expect(navigated.single.bookId, 11);
        expect(navigated.single.start, 4096);
        expect(navigated.single.text, '🦊银狐守在桥边。');
        expect(find.text('银狐等待旅人，这是推测。'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'scope folding hides the primary action and a later scope change refolds an explicitly revealed record',
    (tester) async {
      final signal = ChangeNotifier();
      addTearDown(signal.dispose);
      final answer = _answer(), navigated = <SourceSelection>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ExplanationView(
                value: answer,
                scopeChanges: signal,
                canDisplay: (_) async => false,
                onSource: navigated.add,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final source = find.byKey(
        ValueKey(('explanation-primary-source', answer.id)),
      );
      expect(source, findsNothing);
      expect(navigated, isEmpty);
      await tester.tap(find.text('主动查看这条旧记录'));
      await tester.pumpAndSettle();
      expect(source.hitTestable(), findsOneWidget);
      // Revealing exposes the historical record only. It neither navigates nor
      // dispatches anything; navigation remains an additional explicit action.
      expect(navigated, isEmpty);
      signal.notifyListeners();
      await tester.pump();
      expect(source, findsNothing);
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();
      expect(source, findsNothing);
      expect(navigated, isEmpty);
    },
  );

  testWidgets(
    'actual removed-source history remains stored and its primary action is folded by repository validation',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-primary-source-removed-'),
      ))!;
      final store = ReaderStore.forTest(NativeDatabase.memory());
      try {
        final answer = (await tester.runAsync(() async {
          final originals = await Directory('${root.path}/originals').create();
          Future<int> add(String name, String text) async {
            final file = File('${originals.path}/$name.txt');
            await file.writeAsString(text);
            final id = await store.addBook(name, file.path);
            await store.addBlocks(id, [TextBlock(0, 0, text)]);
            await store.setState(id, 'ready');
            final bytes = utf8.encode(text);
            await store.saveOriginalFingerprint(
              id,
              '$name.txt',
              'txt',
              SourceFingerprint(sha256.convert(bytes).toString(), bytes.length),
            );
            return id;
          }

          final old = await add('old', '银狐守在桥边。');
          final current = await add('current', '新序。银狐守在桥边。');
          final versions = SourceVersions(store, originals);
          await versions.publish(await versions.prepare(old), current);
          final repository = AiRepository(store);
          final value = (await repository.create(
            await store.selection(old, 0, '银狐守在桥边。'.length),
            _profile,
            const CompanionSettings(strict: false, recall: false),
          )).update(content: '保留的旧回答', status: 'complete');
          await repository.save(value);
          final cleanup = SourceCleanup(store, root);
          await cleanup.commit(await cleanup.inspect(old));
          expect(await store.sourceRemoved(old), true);
          expect((await repository.byId(value.id))!.content, value.content);
          return value;
        }))!;
        final navigated = <SourceSelection>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ExplanationView(
                value: answer,
                canDisplay: (value) async {
                  await AiRepository(store).validateFilteredHistory(value);
                  return true;
                },
                onSource: navigated.add,
              ),
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.text('主动查看这条旧记录').evaluate().isNotEmpty,
        );
        expect(
          find.byKey(ValueKey(('explanation-primary-source', answer.id))),
          findsNothing,
        );
        expect(navigated, isEmpty);
        expect((await tester.runAsync(store.usageTotals))!.attempts, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() async {
          expect(root.parent.absolute.path, Directory.systemTemp.absolute.path);
          expect(
            root.uri.pathSegments.where((part) => part.isNotEmpty).last,
            startsWith('bandu-primary-source-removed-'),
          );
          await root.delete(recursive: true);
        });
      }
    },
  );
}
