import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:bandu_reader/ui/idea_label.dart';
import 'package:bandu_reader/ui/ai_markdown.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  testWidgets(
    'selected rendered Markdown enters the idea menu as plain context',
    (tester) async {
      String? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AiMarkdown(
              data: '**银狐**可能负责守桥。',
              onIdea: (text) => selected = text,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final region = tester
          .state<SelectionAreaState>(find.byType(SelectionArea))
          .selectableRegion;
      region.selectAll(SelectionChangedCause.toolbar);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(IdeaLabel));
      await tester.pumpAndSettle();
      expect(selected, '银狐可能负责守桥。');
    },
  );
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('ideas save, library, discussion and keyboard fit $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = FakeViewPadding(
        bottom: size.width < 900 ? 180 : 0,
      );
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.view.resetViewInsets();
      });
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final book = await store.addBook('原创书籍', '/a');
      final repo = IdeaRepository(store), ai = AiRepository(store);
      await ai.saveProfile(
        const ApiProfile(
          id: 'test',
          name: '测试',
          baseUrl: 'https://example.com',
          model: 'local',
          isDefault: true,
        ),
      );
      var requests = 0;
      final session = IdeaSession(
        repo,
        ai,
        MemoryVault()..values['test'] = 'test',
        checkSource: (_, _) async {},
        scopeRevision: () => 0,
        available: () => true,
        requestFactory: () => ImmediateRequest((_) => requests++),
      );
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('compose-app'),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.push<void>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => IdeaComposePage(
                      repository: repo,
                      bookId: book,
                      bookTitle: '原创书籍',
                    ),
                  ),
                ),
                child: const Text('新建测试点子'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('新建测试点子'));
      await tester.pumpAndSettle();
      await settleDatabase(tester);
      await tester.enterText(
        find.byKey(const ValueKey('idea-body')),
        '银狐的种族也许与石桥有关。',
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('idea-tags')),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(find.byKey(const ValueKey('idea-tags')), '种族，伏笔');
      await revealControl(tester, find.text('仅保存'));
      await tester.tap(find.text('仅保存'));
      await settleDatabase(tester);
      final note = (await repo.list()).single;
      expect(note.tags, ['种族', '伏笔']);
      expect(requests, 0);
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('library-app'),
          home: IdeaLibraryPage(
            repository: repo,
            session: session,
            onOpen: (_) async {},
          ),
        ),
      );
      await settleDatabase(tester);
      expect(find.text('跨书灵感总览'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text(note.body),
        100,
        scrollable: find
            .descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(find.text(note.body), findsOneWidget);
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('history-app'),
          home: IdeaHistoryPage(
            repository: repo,
            session: session,
            bookId: book,
            idea: note,
          ),
        ),
      );
      await settleDatabase(tester);
      await tester.enterText(
        find.byKey(const ValueKey('idea-question')),
        '只是猜测，帮我梳理。',
      );
      await tester.tap(find.byTooltip('发送点子追问'));
      await settleDatabase(tester);
      expect(requests, 1);
      expect(
        (await repo.runs(book, ideaId: note.id)).single.question,
        '只是猜测，帮我梳理。',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await settleDatabase(tester);
      session.dispose();
      await store.close();
    });
  }
  testWidgets(
    'Windows emoji span explicitly requests color emoji and Markdown selection exposes the exact label',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: Scaffold(
            body: Column(
              children: [
                const IdeaLabel(),
                AiMarkdown(data: '解释文本', onIdea: (_) {}),
              ],
            ),
          ),
        ),
      );
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byType(IdeaLabel),
          matching: find.byType(Text),
        ),
      );
      final span = (text.textSpan! as TextSpan).children!.last as TextSpan;
      expect(span.text, '\u261d\ufe0f\ud83e\udd13');
      expect(span.style!.fontFamily, 'Segoe UI Emoji');
      final area = tester.widget<SelectionArea>(find.byType(SelectionArea));
      expect(area.onSelectionChanged, isNotNull);
      expect(area.contextMenuBuilder, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );
}
