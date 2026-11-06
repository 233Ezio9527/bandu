import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/idea_editor.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/conversation_test.dart' show ImmediateRequest;
import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show until, screenshot;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native removable contexts, cross-book owner and canonical source navigation',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      final root = await Directory(output).createTemp('idea-context-v055-');
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final capture = GlobalKey();
      var requests = 0;
      final sources = <int, String>{};
      final hashes = <int, String>{};
      tester.testTextInput.register();
      try {
        final notes = IdeaRepository(store), ai = AiRepository(store);
        const profile = ApiProfile(
          id: 'synthetic055',
          name: '合成离线接口',
          baseUrl: 'https://example.invalid',
          model: 'local-synthetic',
          isDefault: true,
        );
        await ai.saveProfile(profile);
        final ids = <int>[];
        for (final name in ['甲书：旧地图', '乙书：桥边的灯']) {
          final file = File('${root.path}/originals/${ids.length}.txt');
          await file.parent.create(recursive: true);
          final text = name.startsWith('甲')
              ? '第一章 地图\n\n银狐守在石桥边，旅人拿出了一幅旧地图。\n\n这仍然需要证据。'
              : '第一章 桥灯\n\n另一位旅人在桥边点亮一盏灯，等待远方的回答。\n\n不同作品的设定不能互相证明。';
          await file.writeAsString(text);
          final book = await store.addBook(name, file.path);
          ids.add(book);
          sources[book] = file.path;
          hashes[book] = (await sha256.bind(file.openRead()).first).toString();
          await store.addBlocks(book, [TextBlock(0, 0, text)]);
          await store.addChapters(book, [
            ChapterEntry('第一章', '', 0, text.length),
          ]);
          await store.setState(book, 'ready');
          await store.markRead(book, [SourceRange(0, text.length)]);
          await store.saveReadingState(book, ReadingState(offset: text.length));
          await ai.saveSettings(
            book,
            const CompanionSettings(profileId: 'synthetic055'),
          );
        }
        final firstSource = await store.selection(ids.first, 8, 16);
        final origin = await ai.create(
          firstSource,
          profile,
          const CompanionSettings(profileId: 'synthetic055'),
        );
        await ai.save(
          origin.update(content: '**可能**只是等待，不能确认。', status: 'complete'),
        );
        final original = IdeaAttachment.original(
          firstSource,
          filterVersion: (await store.filterPolicy(ids.first)).version,
        );
        final interpretation = IdeaAttachment.ai(
          origin,
          '**可能**只是等待，不能确认。',
          filterVersion: (await store.filterPolicy(ids.first)).version,
        );
        final other = IdeaAttachment.original(
          await store.selection(ids.last, 8, 16),
          filterVersion: (await store.filterPolicy(ids.last)).version,
        );
        final one = await notes.add(
          ids.first,
          '地图也许只是传递物，这是我的猜想。',
          ['地图'],
          title: '地图猜想',
          attachments: [original, interpretation],
        );
        final two = await notes.add(
          ids.last,
          '桥灯也许只是等待信号，这是我的猜想。',
          ['桥灯'],
          title: '桥灯猜想',
          attachments: [other],
        );
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              vault: MemoryVault()..values['synthetic055'] = 'synthetic-only',
              requestFactory: () => ImmediateRequest((_) => requests++),
            ),
          ),
        );
        await until(
          tester,
          () async => find
              .byKey(ValueKey('shelf-open-${ids.first}'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byKey(ValueKey('shelf-open-${ids.first}')));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('跨书灵感总览'));
        await until(
          tester,
          () async => find.text('地图猜想').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        Finder tile(String label) => find.ancestor(
          of: find.text(label),
          matching: find.byType(ListTile),
        );
        await tester.tap(
          find.descendant(of: tile('地图猜想'), matching: find.byTooltip('管理点子')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('编辑点子'));
        await until(
          tester,
          () async => find.byType(IdeaEditorPage).evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        final oldCard = find.byKey(
          ValueKey('idea-context-${interpretation.key}'),
        );
        await revealControl(tester, oldCard);
        await until(
          tester,
          () async => find.text('正在核验出处…').evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/contexts-before-removal.png');
        await tester.tap(
          find.descendant(of: oldCard, matching: find.byTooltip('移除这项上下文')),
        );
        await tester.pump();
        await revealControl(tester, find.text('保存修改'));
        await tester.tap(find.text('保存修改'));
        await until(
          tester,
          () async =>
              find.byType(IdeaEditorPage).evaluate().isEmpty &&
              find.text('地图猜想').evaluate().isNotEmpty,
        );
        expect(
          (await notes.byId(one.id))!.attachments.single.key,
          original.key,
        );
        expect(
          jsonDecode(
            (await notes.revisions(one.id)).single['context']! as String,
          )['attachments'],
          hasLength(2),
        );
        await tester.pumpAndSettle();
        for (final label in ['地图猜想', '桥灯猜想']) {
          await tester.ensureVisible(find.text(label));
          await tester.tap(
            find.descendant(of: tile(label), matching: find.byType(Checkbox)),
          );
          await tester.pump();
        }
        await tester.tap(find.text('AI 总结所选 · 保留原始点子'));
        await until(
          tester,
          () async => find.text('选择模型配置与用量归属').evaluate().isNotEmpty,
        );
        expect(requests, 0);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(SimpleDialogOption, '甲书：旧地图'));
        await until(
          tester,
          () async => (await notes.runs(ids.first))
              .any((run) => run.kind == 'summary' && run.status == 'complete'),
        );
        await tester.pumpAndSettle();
        expect(requests, 1);
        final run = (await notes.runs(ids.first)).first;
        expect(
          summarySnapshotNotes(run).map((note) => note.bookId).toSet(),
          ids.toSet(),
        );
        await revealControl(tester, find.text('本次原始点子快照'));
        await tester.tap(find.text('本次原始点子快照'));
        await tester.pumpAndSettle();
        final otherCard = find.byKey(ValueKey('idea-context-${other.key}'));
        await revealControl(tester, otherCard);
        await until(
          tester,
          () async => find
              .descendant(of: otherCard, matching: find.text(other.text))
              .evaluate()
              .isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/cross-book-summary.png');
        await tester.tap(
          find.descendant(of: otherCard, matching: find.text('查看出处')),
        );
        await until(
          tester,
          () async => find.text('上下文出处').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/source-details.png');
        await tester.tap(find.text('回到原文'));
        await until(
          tester,
          () async =>
              find.byType(IdeaHistoryPage).evaluate().isEmpty &&
              find
                  .byWidgetPredicate(
                    (w) => w is EpubSurface && w.window.bookId == ids.last,
                  )
                  .evaluate()
                  .isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/other-book-source.png');
        final landed = tester
            .widget<EpubSurface>(
              find.byWidgetPredicate(
                (w) => w is EpubSurface && w.window.bookId == ids.last,
              ),
            )
            .highlight!;
        expect(landed.bookId, ids.last);
        expect(landed.start, other.start);
        expect(landed.end, other.end);
        expect(landed.text, other.text);
        expect(requests, 1);
        for (final entry in sources.entries) {
          expect(
            (await sha256.bind(File(entry.value).openRead()).first).toString(),
            hashes[entry.key],
          );
        }
        final usage = await store
            .customSelect('SELECT DISTINCT book_id FROM ai_usage_attempts')
            .get();
        expect(usage.map((row) => row.read<int>('book_id')), [ids.first]);
        expect(tester.takeException(), isNull);
        await File('${root.path}/verification.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'books': ids,
            'ideas': [one.id, two.id],
            'run': run.id,
            'sourceHashes': hashes.map((key, value) => MapEntry('$key', value)),
            'removedContextKey': interpretation.key,
            'retainedOriginalKey': original.key,
            'navigation': {
              'book': landed.bookId,
              'start': landed.start,
              'end': landed.end,
              'text': landed.text,
            },
            'syntheticRequests': requests,
            'realApiRequests': 0,
            'usageOwner': ids.first,
            'originalsPreserved': true,
            'physicalAndroidTested': false,
          }),
        );
      } catch (error, stack) {
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
