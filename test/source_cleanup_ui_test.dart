import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/book_storage_page.dart';
import 'package:bandu_reader/ui/source_cleanup_page.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

final _parent = Directory('D:/codex-toolchains/temp/bandu');

class _SourceFixture {
  _SourceFixture(
    this.root,
    this.store,
    this.old,
    this.current,
    this.oldFile,
    this.currentFile,
    this.ideaId,
  );
  final Directory root;
  final ReaderStore store;
  final int old, current, ideaId;
  final File oldFile, currentFile;
}

Future<_SourceFixture> _seed() async {
  await _parent.create(recursive: true);
  final root = await _parent.createTemp('source-cleanup-ui-v056-');
  final store = ReaderStore.forTest(NativeDatabase.memory());
  Future<(int, File)> book(String name, String text) async {
    final file = File(p.join(root.path, 'originals', '$name.txt'));
    await file.parent.create(recursive: true);
    final bytes = utf8.encode(text);
    await file.writeAsBytes(bytes);
    final id = await store.addBook('原创合成版本测试', file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      '$name.txt',
      'txt',
      SourceFingerprint(sha256.convert(bytes).toString(), bytes.length),
    );
    return (id, file);
  }

  final old = await book('old', '银狐沿河岸前行。');
  final current = await book('current', '新增序言。银狐沿河岸前行。');
  await store.publishSourceVersion(
    await store.sourceUpdateTarget(old.$1),
    current.$1,
  );
  final idea = await IdeaRepository(store).add(old.$1, '自己对旧版的想法', []);
  await store.saveQuote(await store.selection(old.$1, 0, 4));
  return _SourceFixture(
    root,
    store,
    old.$1,
    current.$1,
    old.$2,
    current.$2,
    idea.id,
  );
}

Future<void> _close(_SourceFixture fixture) async {
  await fixture.store.close();
  final resolved = await fixture.root.resolveSymbolicLinks();
  final owner = await _parent.resolveSymbolicLinks();
  if (!p.isWithin(owner, resolved) ||
      !p.basename(resolved).startsWith('source-cleanup-ui-v056-')) {
    throw StateError('Refusing to delete an unowned source-cleanup fixture');
  }
  await Directory(resolved).delete(recursive: true);
}

Future<void> _open(
  WidgetTester tester,
  _SourceFixture fixture, {
  int? bookId,
  TargetPlatform platform = TargetPlatform.windows,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(platform: platform),
      home: SourceCleanupScreen(
        store: fixture.store,
        root: fixture.root,
        bookId: bookId ?? fixture.old,
      ),
    ),
  );
  await waitForRealUi(
    tester,
    () =>
        (find
                .byKey(const ValueKey('source-cleanup-metadata'))
                .evaluate()
                .isNotEmpty ||
            find
                .byKey(const ValueKey('source-cleanup-message'))
                .evaluate()
                .isNotEmpty) &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty,
  );
}

Future<void> _review(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('source-cleanup-review')));
  await waitForRealUi(
    tester,
    () =>
        ((find
                    .byKey(const ValueKey('source-cleanup-commit'))
                    .evaluate()
                    .isNotEmpty &&
                tester
                        .widget<FilledButton>(
                          find.byKey(const ValueKey('source-cleanup-commit')),
                        )
                        .onPressed !=
                    null) ||
            find
                .byKey(const ValueKey('source-cleanup-message'))
                .evaluate()
                .isNotEmpty) &&
        find.byType(LinearProgressIndicator).evaluate().isEmpty,
  );
  if (tester
          .widget<FilledButton>(
            find.byKey(const ValueKey('source-cleanup-commit')),
          )
          .onPressed !=
      null) {
    await revealControl(tester, find.text('本次清理影响'));
  }
}

Future<void> _revealRemovedMetadata(WidgetTester tester) async {
  final control = find.byKey(const ValueKey('book-storage-source-removed'));
  // The success notice has its own scroll view before the storage list.
  final scrollable = find
      .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
      .first;
  await tester.scrollUntilVisible(control, -100, scrollable: scrollable);
  await tester.pumpAndSettle();
  await Scrollable.ensureVisible(tester.element(control), alignment: .5);
  await tester.pumpAndSettle();
  expect(control.hitTestable(), findsOneWidget);
}

void main() {
  for (final layout in <(TargetPlatform, Size)>[
    (TargetPlatform.android, const Size(393, 852)),
    (TargetPlatform.android, const Size(852, 393)),
    (TargetPlatform.android, const Size(800, 1280)),
    (TargetPlatform.windows, const Size(1280, 800)),
  ]) {
    testWidgets(
      'old source cleanup opens read-only and confirmation can be cancelled at $layout',
      (tester) async {
        await tester.binding.setSurfaceSize(layout.$2);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final fixture = (await tester.runAsync(_seed))!;
        try {
          await _open(tester, fixture, platform: layout.$1);
          expect(await tester.runAsync(fixture.oldFile.exists), true);
          expect(
            await tester.runAsync(
              () => fixture.store.sourceRemoved(fixture.old),
            ),
            false,
          );
          expect(find.textContaining('银狐沿河岸前行'), findsNothing);
          await _review(tester);
          final content = tester
              .widget<Text>(
                find.byKey(const ValueKey('source-cleanup-preview')),
              )
              .data!;
          expect(content, contains('个人点子与保存的引用：1 条'));
          expect(content, contains('旧引用不会改指到新版'));
          expect(content, contains('数据库文件通常不会立即缩小'));
          expect(content, isNot(contains('银狐沿河岸前行')));
          expect(await tester.runAsync(fixture.oldFile.exists), true);
          await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
          await tester.pumpAndSettle();
          expect(find.text('清理第 1 版旧原文？'), findsOneWidget);
          await tester.tap(find.text('返回检查'));
          await tester.pumpAndSettle();
          expect(await tester.runAsync(fixture.oldFile.exists), true);
          expect(
            await tester.runAsync(
              () => fixture.store.sourceRemoved(fixture.old),
            ),
            false,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await tester.runAsync(() => _close(fixture));
        }
      },
      variant: TargetPlatformVariant.only(layout.$1),
    );
  }

  testWidgets(
    'current source cannot enter cleanup and storage offers the entry only for an old version',
    (tester) async {
      final fixture = (await tester.runAsync(_seed))!;
      try {
        await _open(tester, fixture, bookId: fixture.current);
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('source-cleanup-message')),
              )
              .data,
          contains('当前原文版本不能清理'),
        );
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('source-cleanup-review')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('source-cleanup-commit')),
              )
              .onPressed,
          isNull,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: BookStorageDetailPage(
              key: const ValueKey('current-source-storage'),
              storage: BookStorage(fixture.store, fixture.root),
              bookId: fixture.current,
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () =>
              find.text('原创合成版本测试').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(
          find.byKey(const ValueKey('book-storage-source-cleanup')),
          findsNothing,
        );
        expect(await tester.runAsync(fixture.currentFile.exists), true);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() => _close(fixture));
      }
    },
  );

  testWidgets(
    'confirmed old source cleanup returns to refreshed metadata while retaining user records and current source',
    (tester) async {
      final fixture = (await tester.runAsync(_seed))!;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: BookStorageDetailPage(
              storage: BookStorage(fixture.store, fixture.root),
              bookId: fixture.old,
              sourceOnly: true,
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () =>
              find.text('原创合成版本测试').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        final entry = find.byKey(const ValueKey('book-storage-source-cleanup'));
        await revealControl(tester, entry);
        await tester.tap(entry);
        await waitForRealUi(
          tester,
          () =>
              find
                  .byKey(const ValueKey('source-cleanup-metadata'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await _review(tester);
        await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('source-cleanup-confirm')));
        await waitForRealUi(
          tester,
          () =>
              find.byType(SourceCleanupScreen).evaluate().isEmpty ||
              find.text('旧原文正文已清理').evaluate().isNotEmpty,
        );
        if (find.text('旧原文正文已清理').evaluate().isNotEmpty) {
          await tester.tap(find.text('知道了'));
        }
        await waitForRealUi(
          tester,
          () =>
              find.byType(SourceCleanupScreen).evaluate().isEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await _revealRemovedMetadata(tester);
        expect(
          find.byKey(const ValueKey('book-storage-source-cleanup')),
          findsNothing,
        );
        expect(
          await tester.runAsync(() => fixture.store.sourceRemoved(fixture.old)),
          true,
        );
        expect(await tester.runAsync(fixture.oldFile.exists), false);
        expect(await tester.runAsync(fixture.currentFile.exists), true);
        final note = await tester.runAsync(
          () => IdeaRepository(fixture.store).byId(fixture.ideaId),
        );
        expect(note!.body, '自己对旧版的想法');
        final quote = await tester.runAsync(
          () => fixture.store
              .customSelect(
                'SELECT book_id,start,end,body FROM quotes WHERE book_id=?',
                variables: [Variable(fixture.old)],
              )
              .getSingle(),
        );
        expect(quote!.read<int>('book_id'), fixture.old);
        expect(quote.read<String>('body'), '银狐沿河');
        expect(
          (await tester.runAsync(() => fixture.store.bookVersion(fixture.old)))!
              .currentBookId,
          fixture.current,
        );
        expect(
          (await tester.runAsync(() => fixture.store.usageTotals()))!.attempts,
          0,
        );

        await _open(tester, fixture);
        expect(
          find.byKey(const ValueKey('source-cleanup-removed')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('source-cleanup-review')),
              )
              .onPressed,
          isNull,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() => _close(fixture));
      }
    },
  );

  testWidgets('a stale source preview refuses destructive confirmation', (
    tester,
  ) async {
    final fixture = (await tester.runAsync(_seed))!;
    try {
      await _open(tester, fixture);
      await _review(tester);
      await tester.runAsync(
        () => IdeaRepository(fixture.store).add(fixture.old, '预览后的新点子', []),
      );
      await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('source-cleanup-confirm')));
      await waitForRealUi(
        tester,
        () =>
            find
                .byKey(const ValueKey('source-cleanup-message'))
                .evaluate()
                .isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      expect(
        find.byKey(const ValueKey('source-cleanup-preview')),
        findsNothing,
      );
      expect(await tester.runAsync(fixture.oldFile.exists), true);
      expect(
        await tester.runAsync(() => fixture.store.sourceRemoved(fixture.old)),
        false,
      );
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() => _close(fixture));
    }
  });

  testWidgets('backgrounding invalidates an open old-source confirmation', (
    tester,
  ) async {
    final fixture = (await tester.runAsync(_seed))!;
    try {
      await _open(tester, fixture);
      await _review(tester);
      await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('source-cleanup-confirm')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('source-cleanup-commit')),
            )
            .onPressed,
        isNull,
      );
      expect(await tester.runAsync(fixture.oldFile.exists), true);
      expect(
        await tester.runAsync(() => fixture.store.sourceRemoved(fixture.old)),
        false,
      );
      expect(tester.takeException(), isNull);
    } finally {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() => _close(fixture));
    }
  });

  testWidgets(
    'shared original allows clearing only the old canonical body while preserving the other book',
    (tester) async {
      final fixture = (await tester.runAsync(_seed))!;
      try {
        late int shared;
        await tester.runAsync(() async {
          shared = await fixture.store.addBook('共享合成书', fixture.oldFile.path);
          await fixture.store.addBlocks(shared, [
            const TextBlock(0, 0, '银狐沿河岸前行。'),
          ]);
          await fixture.store.setState(shared, 'ready');
        });
        await tester.pumpWidget(
          MaterialApp(
            home: BookStorageDetailPage(
              storage: BookStorage(fixture.store, fixture.root),
              bookId: fixture.old,
              sourceOnly: true,
            ),
          ),
        );
        final entry = find.byKey(const ValueKey('book-storage-source-cleanup'));
        await waitForRealUi(
          tester,
          () =>
              find.text('原创合成版本测试').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await revealControl(tester, entry);
        await tester.tap(entry);
        await waitForRealUi(
          tester,
          () =>
              find
                  .byKey(const ValueKey('source-cleanup-metadata'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await _review(tester);
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('source-cleanup-preview')),
              )
              .data,
          contains('独占原文件：0 B'),
        );
        await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('source-cleanup-confirm')));
        await waitForRealUi(
          tester,
          () =>
              find.byType(SourceCleanupScreen).evaluate().isEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await _revealRemovedMetadata(tester);
        expect(await tester.runAsync(fixture.oldFile.exists), true);
        expect(
          await tester.runAsync(() => fixture.store.sourceRemoved(fixture.old)),
          true,
        );
        expect(
          (await tester.runAsync(() => fixture.store.selection(shared, 0, 4)))!
              .text,
          '银狐沿河',
        );
        expect(
          await tester.runAsync(() => fixture.store.sourceRemoved(shared)),
          false,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() => _close(fixture));
      }
    },
  );
}
