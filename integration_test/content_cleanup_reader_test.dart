import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/book_storage_page.dart';
import 'package:bandu_reader/ui/book_versions_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/generated_cleanup_page.dart';
import 'package:bandu_reader/ui/source_cleanup_page.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/conversation_test.dart' show ImmediateRequest;
import 'analysis_reader_test.dart' show screenshot, until;

const _largeSha =
    '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb';
const _largeBytes = 56800000;

/// The desktop may stop delivering vsync when its window is occluded. Keep
/// native hit-tested gestures and normal animations, but supply bounded test
/// warm-up frames while a LiveTest pump is waiting. A monotonic wall-clock
/// timestamp lets those animations finish even without a platform timestamp.
class _CleanupTestBinding extends IntegrationTestWidgetsFlutterBinding {
  final _wall = Stopwatch()..start();
  Duration _lastRaw = Duration.zero, _lastWall = Duration.zero;
  bool _warmUpEpochPending = false;

  @override
  void handleBeginFrame(Duration? rawTimeStamp) {
    _warmUpEpochPending = rawTimeStamp == null;
    final now = _wall.elapsed;
    var raw = rawTimeStamp ?? _lastRaw + (now - _lastWall);
    if (raw < _lastRaw) raw = _lastRaw;
    _lastRaw = raw;
    _lastWall = now;
    super.handleBeginFrame(raw);
  }

  @override
  void resetEpoch() {
    if (_warmUpEpochPending) {
      // SchedulerBinding normally resets after a timestamp-less warm-up. We
      // supplied real elapsed time, so retain its epoch to advance animations.
      _warmUpEpochPending = false;
      return;
    }
    super.resetEpoch();
  }

  @override
  Future<void> pump([
    Duration? duration,
    EnginePhase newPhase = EnginePhase.sendSemanticsUpdate,
  ]) {
    final pending = super.pump(duration, newPhase);
    final heartbeat = Timer.periodic(
      const Duration(milliseconds: 30),
      (_) => scheduleWarmUpFrame(),
    );
    return pending
        .timeout(const Duration(seconds: 15))
        .whenComplete(heartbeat.cancel);
  }
}

Future<void> _settle(WidgetTester tester) async {
  // While occluded, hasScheduledFrame can retain an unserved platform-vsync
  // request even after warm-up rendered everything. Wait for two real layout
  // passes with no transient animation callbacks; never disable animations.
  final elapsed = Stopwatch()..start();
  var quiet = 0;
  while (elapsed.elapsed < const Duration(seconds: 15)) {
    await tester.pump(const Duration(milliseconds: 50));
    quiet = tester.binding.transientCallbackCount == 0 ? quiet + 1 : 0;
    if (quiet == 2) return;
  }
  throw StateError(
    'Native cleanup animations did not settle within 15 seconds',
  );
}

Future<void> _revealPageControl(
  WidgetTester tester,
  Finder page,
  Finder target, {
  double delta = 180,
}) async {
  // The complete app retains the underlying reader and earlier routes. Its
  // first Scrollable can be covered by this page, so gestures must target the
  // active route's list after its navigation transition has settled.
  await _settle(tester);
  final pageList = find.descendant(
    of: page,
    matching: find.byType(ListView),
    matchRoot: true,
  );
  final scrollable = find
      // A storage success notice owns a separate scroll view above its list.
      // Scrolling that short notice cannot reveal a lazy metadata list child.
      .descendant(of: pageList, matching: find.byType(Scrollable))
      .hitTestable()
      .first;
  expect(scrollable, findsOneWidget);
  await tester.scrollUntilVisible(target, delta, scrollable: scrollable);
  await _settle(tester);
  await Scrollable.ensureVisible(tester.element(target), alignment: .5);
  await _settle(tester);
  expect(target.hitTestable(), findsOneWidget);
}

Future<void> _revealStorageControl(
  WidgetTester tester,
  Finder target, {
  double delta = 180,
}) => _revealPageControl(
  tester,
  find.byType(BookStorageDetailPage).last,
  target,
  delta: delta,
);

Future<void> _revealSection(
  WidgetTester tester,
  String scrollKey,
  String title,
) async {
  await _settle(tester);
  final target = find.text(title);
  await tester.scrollUntilVisible(
    target,
    160,
    scrollable: find
        .descendant(
          of: find.byKey(ValueKey(scrollKey)),
          matching: find.byType(Scrollable),
        )
        .first,
    maxScrolls: 80,
  );
  await Scrollable.ensureVisible(tester.element(target), alignment: .1);
  await _settle(tester);
  expect(target.hitTestable(), findsOneWidget);
}

void main() {
  _CleanupTestBinding();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native explicit generated and historical-source cleanup with portable backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned D/R diagnostic output required');
      }
      final root = await Directory(output).createTemp('content-cleanup-v056-');
      final originals = Directory(p.join(root.path, 'originals'));
      final store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
      final capture = GlobalKey();
      final captures = <String, String>{};
      final stages = <Map<String, Object?>>[];
      final stageWatch = Stopwatch()..start();
      var offlineRequests = 0;
      Future<void> mark(String name, String status) async {
        final stage = <String, Object?>{
          'name': name,
          'status': status,
          'ms': stageWatch.elapsedMilliseconds,
          'utc': DateTime.now().toUtc().toIso8601String(),
        };
        stages.add(stage);
        await File(p.join(root.path, 'stage.json'))
            .writeAsString(jsonEncode(stage));
        await File(p.join(root.path, 'native-stages.json'))
            .writeAsString(jsonEncode(stages));
      }

      Future<T> step<T>(String name, Future<T> Function() action) async {
        await mark(name, 'begin');
        try {
          final result = await action().timeout(
            const Duration(seconds: 60),
            onTimeout: () =>
                throw StateError('Native cleanup stage timed out: $name'),
          );
          await mark(name, 'complete');
          return result;
        } catch (_) {
          await mark(name, 'failed');
          rethrow;
        }
      }

      Future<void> shot(String name) async {
        await step('screenshot-$name', () async {
          await _settle(tester);
          final path = p.join(root.path, '$name.png');
          await screenshot(capture, path);
          captures[name] = path;
        });
      }

      tester.testTextInput.register();
      try {
        // This is an already verified synthetic 20M-unit fixture. Never read the
        // whole file into Dart or access the installed application's library.
        const seed =
            'D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954';
        final marker =
            jsonDecode(await File('$seed/report.json').readAsString()) as Map;
        final input = File('$seed/originals/navigation-20m.txt');
        if (marker['verified'] != true ||
            marker['units'] != 20000000 ||
            marker['realRequests'] != 0 ||
            await input.length() != _largeBytes ||
            (await sha256.bind(input.openRead()).first).toString() !=
                _largeSha) {
          throw StateError('Verified synthetic large source required');
        }
        final oldImport = await step(
          'import-old-source',
          () => BookImportJob(
            store,
            originals,
          ).run('原生清理验证.txt', input.openRead()),
        );
        expect(oldImport.status, BookImportStatus.imported);
        final old = oldImport.bookId!;
        final oldBook = (await store.books()).single;
        final oldFile = File(oldBook.path);
        expect(oldBook.units, 20000000);
        expect(
          (await store.originalFingerprint(old))!.fingerprint.sha256,
          _largeSha,
        );
        const currentText = '第一章 新版\n\n银狐在新版河岸等候旅人。\n\n这是独立保留的当前原文。';
        final currentImport = await step(
          'import-current-source',
          () => BookImportJob(store, originals).run(
            '原生清理验证.txt',
            Stream.value(utf8.encode(currentText)),
            updateBookId: old,
          ),
        );
        expect(currentImport.status, BookImportStatus.imported);
        expect(currentImport.updated, true);
        final current = currentImport.bookId!;
        final currentBook = (await store.books()).singleWhere(
          (book) => book.id == current,
        );
        final currentFile = File(currentBook.path);
        final currentHash = (await sha256.bind(currentFile.openRead()).first)
            .toString();
        final currentTitle = (await ShelfRepository(store, root).byId(current))!
            .book
            .title;
        final ai = AiRepository(store), notes = IdeaRepository(store);
        const profile = ApiProfile(
          id: 'synthetic-cleanup-v056',
          name: '原生离线验证',
          baseUrl: 'https://example.invalid',
          model: 'synthetic',
          isDefault: true,
        );
        const settings = CompanionSettings(profileId: 'synthetic-cleanup-v056');
        await ai.saveProfile(profile);
        for (final id in [old, current]) {
          await ai.saveSettings(id, settings);
        }
        final source = await store.selection(old, 0, 8);
        await store.markRead(old, [const SourceRange(0, 8)]);
        await store.saveQuote(source);
        var explanation = (await ai.create(source, profile, settings)).update(
          content: '**离线原生旧解释**：这是保存的合成生成正文。',
          status: 'complete',
          usage: 37,
        );
        await ai.save(explanation);
        final note = await notes.add(
          old,
          '自己的旧版想法完整保留',
          ['验证'],
          explanationId: explanation.id,
          excerpt: '保存的合成生成正文',
        );
        final usageId = await store.beginUsageAttempt(
          bookId: old,
          callId: 'synthetic-history-v056',
          attempt: 1,
          task: 'explain',
          profileId: profile.id,
          profileName: profile.name,
          model: profile.model,
          inputBytes: 24,
          messageCount: 2,
          outputLimit: 100,
        );
        await store.updateUsageAttempt(
          usageId,
          outputBytes: 48,
          reportedTotal: 37,
          reportedInput: 21,
          reportedOutput: 16,
          state: 'complete',
        );
        final usageBefore = jsonEncode(
          (await store
                  .customSelect('SELECT * FROM ai_usage_attempts ORDER BY id')
                  .get())
              .map((row) => row.data)
              .toList(),
        );

        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: root,
              vault: MemoryVault()..values[profile.id] = 'synthetic-only',
              requestFactory: () => ImmediateRequest((_) => offlineRequests++),
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$current')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-$current')));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await _settle(tester);
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('存储与备份'));
        await until(
          tester,
          () async => find.text('逐书存储与缓存').evaluate().isNotEmpty,
        );
        await _revealPageControl(
          tester,
          find.byKey(const ValueKey('maintenance-content')),
          find.text('逐书存储与缓存'),
        );
        await tester.tap(find.text('逐书存储与缓存'));
        await until(
          tester,
          () async =>
              find.byType(BookStoragePage).evaluate().isNotEmpty &&
              find.text(currentTitle).evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await tester.tap(find.text(currentTitle));
        await until(
          tester,
          () async =>
              find
                  .byKey(const ValueKey('family-storage-heading'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(
          find.byKey(const ValueKey('book-storage-source-cleanup')),
          findsNothing,
        );
        await _revealStorageControl(
          tester,
          find.byKey(const ValueKey('family-version-breakdown')),
        );
        await tester.tap(
          find.byKey(const ValueKey('family-version-breakdown')),
        );
        await until(
          tester,
          () async =>
              find.byType(BookVersionsPage).evaluate().isNotEmpty &&
              find.byKey(ValueKey('source-version-$old')).evaluate().isNotEmpty,
        );
        await _settle(tester);
        await tester.tap(find.byKey(ValueKey('source-version-$old')));
        await until(
          tester,
          () async =>
              find.text('仅统计此原文版本；其他版本与历史保留。').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );

        // Both cleanup paths are entered through the actual maintenance routes.
        await _revealStorageControl(
          tester,
          find.byKey(const ValueKey('book-storage-generated-cleanup')),
        );
        await tester.tap(
          find.byKey(const ValueKey('book-storage-generated-cleanup')),
        );
        final generatedRow = find.byKey(
          ValueKey('generated-row-explanation:${explanation.id}'),
        );
        await until(
          tester,
          () async =>
              generatedRow.evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await _revealPageControl(
          tester,
          find.byType(GeneratedCleanupScreen),
          generatedRow,
        );
        await tester.tap(generatedRow);
        await tester.pump();
        Future<void> reviewGenerated() => step('generated-review', () async {
          await tester.tap(
            find.byKey(const ValueKey('generated-cleanup-review')),
          );
          await until(
            tester,
            () async =>
                find
                    .byKey(const ValueKey('generated-cleanup-commit'))
                    .evaluate()
                    .isNotEmpty &&
                tester
                        .widget<FilledButton>(
                          find.byKey(
                            const ValueKey('generated-cleanup-commit'),
                          ),
                        )
                        .onPressed !=
                    null &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty,
          );
          await _revealSection(tester, 'generated-cleanup-scroll', '本批清理影响');
        });

        Future<void> confirmGenerated() => step('generated-confirm', () async {
          await tester.tap(
            find.byKey(const ValueKey('generated-cleanup-commit')),
          );
          await _settle(tester);
          await tester.tap(
            find.byKey(const ValueKey('generated-cleanup-confirm')),
          );
        });

        await reviewGenerated();
        final generatedPreview = tester
            .widget<Text>(
              find.byKey(const ValueKey('generated-cleanup-preview')),
            )
            .data!;
        expect(generatedPreview, contains('个人点子：1 条'));
        expect(generatedPreview, isNot(contains(explanation.content)));
        await shot('generated-preview');
        await tester.tap(
          find.byKey(const ValueKey('generated-cleanup-commit')),
        );
        await _settle(tester);
        await shot('generated-confirm-cancelled');
        await tester.tap(find.text('返回检查'));
        await _settle(tester);
        expect((await ai.byId(explanation.id))!.content, explanation.content);
        expect(
          await store.generatedRemoved('explanation', explanation.id),
          false,
        );
        explanation = explanation.update(
          content: '${explanation.content}（预览后修改）',
        );
        await ai.save(explanation);
        await confirmGenerated();
        await until(
          tester,
          () async =>
              find
                  .byKey(const ValueKey('generated-cleanup-message'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('generated-cleanup-message')),
              )
              .data,
          contains('本批清理未提交'),
        );
        expect((await ai.byId(explanation.id))!.content, explanation.content);
        await shot('generated-stale-rejected');
        await reviewGenerated();
        await confirmGenerated();
        await until(
          tester,
          () async =>
              find.byType(GeneratedCleanupScreen).evaluate().isEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(
          await store.generatedRemoved('explanation', explanation.id),
          true,
        );
        expect((await ai.byId(explanation.id))!.content, isEmpty);
        expect((await notes.byId(note.id))!.excerpt, note.excerpt);
        expect(await oldFile.exists(), true);
        await shot('generated-complete');

        await _revealStorageControl(
          tester,
          find.byKey(const ValueKey('book-storage-source-cleanup')),
        );
        await tester.tap(
          find.byKey(const ValueKey('book-storage-source-cleanup')),
        );
        await until(
          tester,
          () async =>
              find
                  .byKey(const ValueKey('source-cleanup-metadata'))
                  .evaluate()
                  .isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        Future<void> reviewSource() => step('source-review', () async {
          await tester.tap(find.byKey(const ValueKey('source-cleanup-review')));
          await until(
            tester,
            () async =>
                find
                    .byKey(const ValueKey('source-cleanup-commit'))
                    .evaluate()
                    .isNotEmpty &&
                tester
                        .widget<FilledButton>(
                          find.byKey(const ValueKey('source-cleanup-commit')),
                        )
                        .onPressed !=
                    null &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty,
          );
          await _revealSection(tester, 'source-cleanup-scroll', '本次清理影响');
        });

        Future<void> confirmSource() => step('source-confirm', () async {
          await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
          await _settle(tester);
          await tester.tap(
            find.byKey(const ValueKey('source-cleanup-confirm')),
          );
        });

        await reviewSource();
        final sourcePreview = tester
            .widget<Text>(find.byKey(const ValueKey('source-cleanup-preview')))
            .data!;
        expect(sourcePreview, contains('旧引用不会改指到新版'));
        await shot('source-preview-20m');
        await tester.tap(find.byKey(const ValueKey('source-cleanup-commit')));
        await _settle(tester);
        await shot('source-confirm-cancelled');
        await tester.tap(find.text('返回检查'));
        await _settle(tester);
        expect(await oldFile.exists(), true);
        expect(await store.sourceRemoved(old), false);
        await notes.add(old, '预览之后新保存的个人点子', ['保留']);
        await confirmSource();
        await until(
          tester,
          () async =>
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
        expect(await oldFile.exists(), true);
        expect(await store.sourceRemoved(old), false);
        await shot('source-stale-rejected');
        await step('source-refresh-after-stale', () async {
          await tester.tap(find.byTooltip('刷新旧版状态'));
          await until(
            tester,
            () async =>
                find
                    .byKey(const ValueKey('source-cleanup-metadata'))
                    .evaluate()
                    .isNotEmpty &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty,
          );
        });
        await reviewSource();
        await confirmSource();
        await step(
          'source-wait-commit-or-pending-dialog',
          () => until(
            tester,
            () async =>
                find.byType(SourceCleanupScreen).evaluate().isEmpty ||
                find.text('旧原文正文已清理').evaluate().isNotEmpty,
          ),
        );
        if (find.text('旧原文正文已清理').evaluate().isNotEmpty) {
          await step(
            'source-acknowledge-pending-dialog',
            () => tester.tap(find.text('知道了')),
          );
        }
        await step(
          'source-wait-detail-return',
          () => until(
            tester,
            () async =>
                find.byType(SourceCleanupScreen).evaluate().isEmpty &&
                find.byType(LinearProgressIndicator).evaluate().isEmpty,
          ),
        );
        await step(
          'source-reveal-retained-metadata',
          () => _revealStorageControl(
            tester,
            find.byKey(const ValueKey('book-storage-source-removed')),
            delta: -180,
          ),
        );
        await shot('source-complete-metadata');
        expect(await store.sourceRemoved(old), true);
        final sourceFilePendingAtFirstCommit = await oldFile.exists();
        if (sourceFilePendingAtFirstCommit) {
          expect(
            (await store.customSelect('SELECT name FROM file_cleanup').get())
                .map((row) => row.read<String>('name')),
            contains('originals/${p.basename(oldFile.path)}'),
          );
        }
        expect(await currentFile.exists(), true);
        expect(
          (await sha256.bind(currentFile.openRead()).first).toString(),
          currentHash,
        );
        expect(
          (await store.selection(current, 0, currentText.length)).text,
          currentText,
        );
        expect((await store.bookVersion(old)).currentBookId, current);
        final saved = (await notes.byId(note.id))!;
        expect(saved.body, note.body);
        expect(saved.excerpt, note.excerpt);
        expect(saved.explanationId, explanation.id);
        final quote = await store
            .customSelect(
              'SELECT start,end,body FROM quotes WHERE book_id=?',
              variables: [Variable(old)],
            )
            .getSingle();
        expect(quote.read<String>('body'), source.text);
        expect(quote.read<int>('start'), source.start);
        expect(quote.read<int>('end'), source.end);
        expect(
          (await store
                  .customSelect(
                    'SELECT count(*) n FROM blocks WHERE book_id=?',
                    variables: [Variable(old)],
                  )
                  .getSingle())
              .read<int>('n'),
          0,
        );
        final usageAfter = jsonEncode(
          (await store
                  .customSelect('SELECT * FROM ai_usage_attempts ORDER BY id')
                  .get())
              .map((row) => row.data)
              .toList(),
        );
        expect(usageAfter, usageBefore);
        expect((await store.usageTotals()).reportedTokens, 37);
        expect(offlineRequests, 0);

        // A write during the unlocked ownership/hash scan conservatively keeps
        // the original in the safe queue. Close the actual reader, then make
        // an explicit diagnostic maintenance retry; this is not a UI button or
        // a guarantee of immediate file deletion at the first SQL commit.
        await step('close-maintenance-and-reader', () async {
          Navigator.of(tester.element(find.byType(BookStorageDetailPage).last))
              .popUntil((route) => route.isFirst);
          await _settle(tester);
          final back = find.byTooltip('返回书架');
          expect(back.hitTestable(), findsOneWidget);
          await tester.tap(back);
          await until(
            tester,
            () async => find.byType(EpubSurface).evaluate().isEmpty,
          );
          await _settle(tester);
        });
        if (sourceFilePendingAtFirstCommit) {
          await step(
            'explicit-maintenance-file-retry-after-reader-close',
            () => ShelfRepository(store, root).cleanup(),
          );
        }
        expect(await oldFile.exists(), false);
        expect(
          (await store.customSelect('SELECT name FROM file_cleanup').get()).map(
            (row) => row.read<String>('name'),
          ),
          isNot(contains('originals/${p.basename(oldFile.path)}')),
        );

        final backup = await step(
          'backup-create',
          () => LibraryBackup(
            store,
            root,
            root,
          ).create(Directory(p.join(root.path, 'backup-export'))),
        );
        final inspected = await step(
          'backup-inspect',
          () => LibraryBackup(store, root, root).inspect(backup),
        );
        expect(inspected.books, 2);
        expect(inspected.logicalBooks, 1);
        expect(inspected.includesCredentials, false);
        final restoredDb = sqlite.sqlite3.open(
          p.join(inspected.directory, 'reader.sqlite'),
          mode: sqlite.OpenMode.readOnly,
        );
        try {
          expect(
            restoredDb
                .select('SELECT book_id FROM removed_sources')
                .single['book_id'],
            old,
          );
          expect(
            restoredDb
                .select('SELECT kind,row_id FROM removed_generated')
                .single['row_id'],
            explanation.id,
          );
          expect(
            restoredDb.select('SELECT body,excerpt FROM ideas WHERE id=?', [
              note.id,
            ]).single['excerpt'],
            note.excerpt,
          );
          expect(
            restoredDb.select(
              'SELECT content FROM ai_explanations WHERE id=?',
              [explanation.id],
            ).single['content'],
            '',
          );
          expect(
            restoredDb.select('SELECT count(*) n FROM blocks WHERE book_id=?', [
              old,
            ]).single['n'],
            0,
          );
          expect(
            restoredDb.select(
              'SELECT sha256 FROM original_fingerprints WHERE book_id=?',
              [current],
            ).single['sha256'],
            currentHash,
          );
          expect(
            restoredDb
                .select('SELECT reported_total FROM ai_usage_attempts')
                .single['reported_total'],
            37,
          );
          expect(restoredDb.select('PRAGMA foreign_key_check'), isEmpty);
        } finally {
          restoredDb.close();
        }
        expect((await activeLibrary(root)).path, root.path);
        expect(
          await Directory(p.join(root.path, 'library-activations')).exists(),
          false,
        );
        expect(tester.takeException(), isNull);
        await File(p.join(root.path, 'result.json')).writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'version': '0.56.0',
            'schema': readerSchemaVersion,
            'processId': pid,
            'oldBookId': old,
            'currentBookId': current,
            'explanationId': explanation.id,
            'oldUnitsBefore': 20000000,
            'oldOriginalBytes': _largeBytes,
            'oldOriginalSha256': _largeSha,
            'oldOriginalDeleted': !await oldFile.exists(),
            'oldCanonicalRowsAfter': 0,
            'currentSource': currentFile.path,
            'currentSourceSha256': currentHash,
            'currentCanonicalPreserved': true,
            'noteId': note.id,
            'noteBodyPreserved': saved.body == note.body,
            'savedAiExcerptPreserved': saved.excerpt == note.excerpt,
            'savedQuotePreserved': true,
            'historicalUsageAttempts': 1,
            'historicalReportedTokens': 37,
            'usageRowsUnchanged': usageAfter == usageBefore,
            'generatedPreviewCancelled': true,
            'generatedStaleRefused': true,
            'generatedConfirmed': true,
            'sourcePreviewCancelled': true,
            'sourceStaleRefused': true,
            'sourceConfirmed': true,
            'sourceFilePendingAtFirstCommit': sourceFilePendingAtFirstCommit,
            'explicitCleanupRetryAfterReaderClosed':
                sourceFilePendingAtFirstCommit,
            'retryWasDiagnosticMaintenanceCall': sourceFilePendingAtFirstCommit,
            'generatedPreview': generatedPreview,
            'sourcePreview': sourcePreview,
            'backup': backup.path,
            'backupSha256': (await sha256.bind(backup.openRead()).first)
                .toString(),
            'backupBytes': await backup.length(),
            'inspectedDirectory': inspected.directory,
            'backupIncludesCredentials': inspected.includesCredentials,
            'backupActivated': false,
            'screenshots': captures,
            'offlineRequests': offlineRequests,
            'realApiRequests': 0,
            'testWarmUpFramesWhilePumpWaits': true,
          }),
        );
      } catch (error, stack) {
        await mark('test-error', 'failed');
        await File(p.join(root.path, 'error.txt'))
            .writeAsString('$error\n$stack');
        rethrow;
      } finally {
        await step('dispose-widget', () => tester.pumpWidget(const SizedBox()));
        await step('close-database', store.close);
      }
    },
    timeout: const Timeout(Duration(minutes: 12)),
  );
}
