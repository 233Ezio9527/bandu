import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/quota_policy.dart';
import 'package:bandu_reader/ai/usage_quota.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_matching.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/book_versions_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/ai_quota_page.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/picker_stub.dart';
import 'analysis_reader_test.dart' show screenshot, until, reveal;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native source update retains original references, history and portable backup',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned root required');
      final root = await Directory(output).createTemp('source-versions-v051-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final originals = Directory('${root.path}/originals');
      final capture = GlobalKey();
      var requests = 0;
      const original = '第一章 河岸\n银狐沿河岸前行，在桥边等候失散的朋友。\n读者留下了属于旧版的划线与解释。\n';
      const updated = '第一章 新增的序言\n这是后来加入的开场。\n$original';
      Future<String> digest(File f) async =>
          (await sha256.bind(f.openRead()).first).toString();
      int? displayed() => find.byType(EpubSurface).evaluate().length == 1
          ? tester.widget<EpubSurface>(find.byType(EpubSurface)).window.bookId
          : null;
      try {
        final imported = await BookImportJob(
          store,
          originals,
        ).run('同名版本.txt', Stream.value(utf8.encode(original)));
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        final old = imported.bookId!;
        final shelf = ShelfRepository(store, root);
        final oldBook = (await shelf.byId(old))!.book;
        final source = await store.selection(old, 7, 29);
        await store.saveQuote(source);
        await store.markRead(old, [SourceRange(0, original.length)]);
        await store.saveReadingState(
          old,
          const ReadingState(offset: 10, fontSize: 24),
        );
        final ai = AiRepository(store);
        await ai.saveSettings(
          old,
          const CompanionSettings(
            quota: AiQuotaPolicy(mode: AiQuotaMode.pause, limit: 5),
          ),
        );
        const profile = ApiProfile(
          id: 'synthetic-only',
          name: '离线证据',
          baseUrl: 'https://example.invalid',
          model: 'offline',
        );
        final explanation = await ai.create(
          source,
          profile,
          const CompanionSettings(),
        );
        await ai.save(
          explanation.update(
            content: '离线测试保存的旧版解释，不发起网络请求。',
            status: 'complete',
          ),
        );
        final quotaAttempt = await store.beginUsageAttempt(
          bookId: old,
          callId: 'synthetic-source-quota-seed',
          attempt: 1,
          task: 'explanation',
          profileId: profile.id,
          profileName: profile.name,
          model: profile.model,
          inputBytes: 1,
          messageCount: 1,
          outputLimit: 64,
        );
        await store.updateUsageAttempt(
          quotaAttempt,
          outputBytes: 0,
          reportedTotal: 5,
          state: 'complete',
        );
        final incoming = await File('${root.path}/incoming.txt')
            .writeAsString(updated);
        FilePicker.platform = FixturePicker([
          PlatformFile(
            name: '同名版本.txt',
            path: incoming.absolute.path,
            size: incoming.lengthSync(),
            readStream: incoming.openRead(),
          ),
        ]);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: originals,
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('No network permitted');
              },
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.byKey(ValueKey('shelf-open-$old')).evaluate().isNotEmpty,
        );
        await tester.tap(find.text('导入'));
        await until(
          tester,
          () async => find.text('同名文件内容不同').evaluate().isNotEmpty,
        );
        // Import remains busy behind this explicit choice; its progress
        // indicator intentionally never settles while awaiting user input.
        await tester.pump(const Duration(milliseconds: 400));
        await screenshot(capture, '${root.path}/update-decision.png');
        await tester.tap(find.byKey(ValueKey('source-import-update-$old')));
        await tester.tap(find.byKey(const ValueKey('source-import-confirm')));
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('import-review-confirm'))
              .evaluate()
              .any((entry) => (entry.widget as FilledButton).onPressed != null),
        );
        expect((await store.books()).map((book) => book.id), [old]);
        expect((await store.bookVersion(old)).currentBookId, old);
        expect(await File(oldBook.path).readAsString(), original);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byKey(const ValueKey('import-review-confirm')));
        await until(
          tester,
          () async => displayed() != null && displayed() != old,
        );
        final next = (await store.bookVersion(old)).currentBookId;
        expect((await checkBookQuota(store, next)).countedTokens, 5);
        expect((await checkBookQuota(store, next)).reached, true);
        await expectLater(
          authorizeBookQuota(store, next),
          throwsA(isA<ChatFailure>()),
        );
        expect(displayed(), next);
        expect((await store.readingState(next)).fontSize, 24);
        expect(find.byType(ImportAnalysisPrompt), findsNothing);
        expect(await store.quotes(next), isEmpty);
        expect(await ai.history(next), isEmpty);
        expect((await shelf.page()).total, 1);
        expect(await File(oldBook.path).readAsString(), original);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/new-version-reader.png');
        await tester.tap(find.byTooltip('更多'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('原文版本'));
        await until(
          tester,
          () async =>
              find.byType(BookVersionsPage).evaluate().isNotEmpty &&
              find.byKey(ValueKey('source-version-$old')).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/retained-versions.png');
        await tester.tap(find.byKey(ValueKey('source-version-$old')));
        await until(tester, () async => displayed() == old);
        await tester.pumpAndSettle();
        expect(find.textContaining('正在阅读保留的旧原文'), findsOneWidget);
        await screenshot(capture, '${root.path}/old-version-reader.png');
        unawaited(
          Navigator.of(tester.element(find.byType(EpubSurface))).push<void>(
            MaterialPageRoute(
              builder: (_) => AiQuotaPage(repository: ai, bookId: old),
            ),
          ),
        );
        await until(
          tester,
          () async =>
              find.text('额度计入 5 token（已报告＋未知估算上界）').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/shared-version-quota.png');
        await reveal(tester, find.byKey(const ValueKey('quota-reset')));
        await tester.tap(find.byKey(const ValueKey('quota-reset')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('开始新一轮'));
        await until(
          tester,
          () async => find.text('新一轮额度已开始，历史保留').evaluate().isNotEmpty,
        );
        expect((await ai.settings(next)).quota.afterAttemptId, quotaAttempt);
        expect((await checkBookQuota(store, old)).countedTokens, 0);
        expect(await authorizeBookQuota(store, old), '');
        await tester.pageBack();
        await until(tester, () async => displayed() == old);
        final matched = await SourceMatcher(
          store,
          shelf,
        ).matchCurrent(source, canUse: (_) async => true);
        expect(matched.status, SourceMatchStatus.matched);
        expect(matched.source!.start, updated.indexOf(source.text));
        expect((await store.quotes(old)).single.text, source.text);
        expect((await ai.byId(explanation.id))!.source.bookId, old);
        final backup = LibraryBackup(store, root, root);
        final archive = await backup.create(Directory('${root.path}/backup'));
        final preview = await backup.inspect(archive);
        final restored = ReaderStore(
          File('${preview.directory}/reader.sqlite'),
        );
        try {
          expect((await restored.bookVersion(old)).currentBookId, next);
          expect((await restored.bookVersionPage(next)).length, 2);
          expect((await restored.quotes(old)).single.text, source.text);
        } finally {
          await restored.close();
        }
        expect((await store.usageTotals()).attempts, 1);
        expect(requests, 0);
        expect(tester.takeException(), isNull);
        final nextBook = (await shelf.byId(next))!.book;
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'generationAttempts': requests,
            'syntheticQuotaAttemptId': quotaAttempt,
            'quotaBlockedAfterUpdate': true,
            'oldSourceUsesCurrentRoundAfterManualReset': true,
            'schema': store.schemaVersion,
            'oldBookId': old,
            'newBookId': next,
            'familyId': (await store.bookVersion(next)).familyId,
            'original': oldBook.path,
            'originalSha256': await digest(File(oldBook.path)),
            'originalText': original,
            'updated': nextBook.path,
            'updatedSha256': await digest(File(nextBook.path)),
            'updatedText': updated,
            'quoteStart': source.start,
            'quoteEnd': source.end,
            'quoteText': source.text,
            'matchedStart': matched.source!.start,
            'explanationId': explanation.id,
            'backup': archive.path,
            'restored': preview.directory,
            'normalAppEntryUsed': true,
            'partialProfileNotReleaseMemory': true,
          }),
        );
      } finally {
        FilePicker.platform = FixturePicker(const []);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await waitForEpubImages();
        await store.close();
      }
    },
  );
}
