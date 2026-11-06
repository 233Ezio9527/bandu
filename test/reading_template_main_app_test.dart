import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/companion_templates.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/reading_canvas.dart';
import 'package:bandu_reader/ui/template_field_dialog.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

class _CapturedRequest extends ChatRequest {
  _CapturedRequest(this.onDispatch);
  final VoidCallback onDispatch;

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    onDispatch();
    yield const ChatEvent(text: '不应出现的模板请求', finish: 'stop');
  }
}

Iterable<TextSpan> _spans(InlineSpan span) sync* {
  if (span is! TextSpan) return;
  yield span;
  for (final child in span.children ?? const <InlineSpan>[]) {
    yield* _spans(child);
  }
}

List<TextStyle> _bodyStyles(WidgetTester tester) => [
  for (final paragraph in tester.renderObjectList<RenderParagraph>(
    find.descendant(
      of: find.byType(ContinuousReader),
      matching: find.byType(RichText),
    ),
  ))
    for (final span in _spans(paragraph.text))
      if (span.text?.contains('第二章锚点正文') == true && span.style != null)
        span.style!,
];

void _expectBodyStyle(
  WidgetTester tester,
  ReadingOptions reading,
  double fontSize,
) {
  final styles = _bodyStyles(tester);
  expect(
    styles,
    isNotEmpty,
    reason: 'assert the rendered source paragraph, not a settings label',
  );
  for (final style in styles) {
    expect(style.fontSize, fontSize);
    expect(style.fontFamily, reading.family);
    expect(style.height, closeTo(reading.lineHeight, .000001));
    expect(style.color, Color(reading.foreground!));
  }
  final canvas = find
      .descendant(
        of: find.byType(ContinuousReader),
        matching: find.byType(ReadingCanvas),
      )
      .first;
  expect(tester.widget<ReadingCanvas>(canvas).options, reading);
  final background = find
      .descendant(of: canvas, matching: find.byType(ColoredBox))
      .first;
  expect(
    tester.widget<ColoredBox>(background).color,
    Color(reading.background!),
  );
}

void main() {
  testWidgets(
    'applying only reading template fields refreshes the open reader at its canonical chapter and preserves destination permissions and progress',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final ai = AiRepository(store);
      final shelf = ShelfRepository(store, Directory.systemTemp);
      final paragraphs = [
        for (final name in ['第一章', '第二章', '第三章'])
          ('$name锚点正文，${'银狐守着石桥，旅人沿河行走。' * 12}\n\n') * 18,
      ];
      final body = paragraphs.join();
      final second = paragraphs.first.length;
      final third = second + paragraphs[1].length;
      final target = await store.addBook('模板排版目标书', '/template-target.txt');
      final source = await store.addBook('模板来源进度不同', '/template-source.txt');
      const targetReading = ReadingOptions(
        font: 'sans',
        lineHeight: 1.4,
        paragraphGap: .3,
        margin: 16,
        firstLineIndent: 0,
        hideUnreadTitles: true,
        foreground: 0xff112233,
        background: 0xfff2f3f4,
      );
      const sourceReading = ReadingOptions(
        font: 'serif',
        lineHeight: 2.2,
        paragraphGap: 1.3,
        margin: 42,
        firstLineIndent: 3,
        foreground: 0xffe1d8c8,
        background: 0xff202a30,
      );
      const appliedReading = ReadingOptions(
        font: 'serif',
        lineHeight: 2.2,
        paragraphGap: 1.3,
        margin: 42,
        firstLineIndent: 3,
        hideUnreadTitles: true,
        foreground: 0xffe1d8c8,
        background: 0xff202a30,
      );
      const targetAi = CompanionSettings(
        profileId: 'target-api',
        prompt: '目标共同提示词必须保持',
        tone: '客观讲解',
        length: '简短',
        extension: '只回答当前问题',
        recall: false,
      );
      const sourceAi = CompanionSettings(
        profileId: 'source-api',
        strict: false,
        historicalRead: true,
        prompt: '来源提示词不应覆盖目标',
        tone: '轻松朋友',
        length: '深入',
        extension: '深入讨论',
        intents: ['语言辅助'],
      );
      const targetProfile = ApiProfile(
        id: 'target-api',
        name: '目标离线接口',
        baseUrl: 'https://example.invalid',
        model: 'target-model',
        isDefault: true,
      );
      await ai.saveProfile(targetProfile);
      await ai.saveProfile(
        const ApiProfile(
          id: 'source-api',
          name: '来源离线接口',
          baseUrl: 'https://example.invalid',
          model: 'source-model',
        ),
      );
      for (final book in [target, source]) {
        await store.addBlocks(book, [
          TextBlock(0, 0, paragraphs[0]),
          TextBlock(1, second, paragraphs[1]),
          TextBlock(2, third, paragraphs[2]),
        ]);
        await store.addChapters(book, [
          ChapterEntry('第一章', '', 0, second),
          ChapterEntry('第二章', '', second, third),
          ChapterEntry('第三章', '', third, body.length),
        ]);
        await store.setState(book, 'ready');
      }
      await shelf.saveReading(target, targetReading);
      await shelf.saveReading(source, sourceReading);
      await store.saveReadingState(
        target,
        ReadingState(offset: second, fontSize: 18, chapterOrdinal: 1),
        recordRead: false,
      );
      await store.saveReadingState(
        source,
        ReadingState(offset: third + 200, fontSize: 28, chapterOrdinal: 2),
        recordRead: false,
      );
      await store.markRead(target, [SourceRange(second, third)]);
      await store.markRead(source, [SourceRange(0, body.length)]);
      await store.recordReached(target, third);
      await store.recordReached(source, body.length);
      await ai.saveSettings(target, targetAi);
      await ai.saveSettings(source, sourceAi);
      await store.saveAnalysisOptions(target, 'none', '目标解析关注方向');
      await store.saveAnalysisOptions(source, 'full', '来源解析关注方向');
      final old = await ai.create(
        await store.selection(target, second, second + 20),
        targetProfile,
        targetAi,
      );
      await ai.save(old.update(content: '目标原有解释不可覆盖', status: 'complete'));
      final templates = CompanionTemplateRepository(ai);
      final entry = await templates.capture('仅排版主入口模板', source, sourceAi);
      await templates.saveEntry(entry);
      var dispatches = 0;
      try {
        await tester.pumpWidget(
          BanduApp(
            store: store,
            library: Directory.systemTemp,
            vault: MemoryVault()
              ..values['target-api'] = 'offline-target'
              ..values['source-api'] = 'offline-source',
            requestFactory: () => _CapturedRequest(() => dispatches++),
          ),
        );
        await settleDatabase(tester);
        await tester.ensureVisible(find.text('模板排版目标书'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('模板排版目标书'));
        await waitForRealUi(
          tester,
          () =>
              find.byType(ContinuousReader).evaluate().isNotEmpty &&
              _bodyStyles(tester).isNotEmpty,
          reason:
              'the target book must open at its saved second-chapter source',
        );
        await tester.pump(const Duration(seconds: 3));
        await settleDatabase(tester);
        final beforeReader = tester.widget<ContinuousReader>(
          find.byType(ContinuousReader),
        );
        expect(beforeReader.bookId, target);
        expect(beforeReader.fontSize, 18);
        expect(beforeReader.options, targetReading);
        expect(beforeReader.chapter.ordinal, 1);
        expect(beforeReader.targetOffset, second);
        _expectBodyStyle(tester, targetReading, 18);
        final beforeState = await store.readingState(target);
        expect(beforeState.offset, second);
        final beforeRead = await store.readRanges(target, 0, body.length);
        expect(beforeRead, [SourceRange(second, third)]);
        final beforeReached = await store.farthestReached(target);
        final beforeAnalysis = await store.analysisOptions(target);
        final beforeAi = (await ai.settings(target)).toJson();
        final sourceState = await store.readingState(source);
        final sourceRead = await store.readRanges(source, 0, body.length);
        final beforeVisits =
            (await store
                    .customSelect(
                      'SELECT COUNT(*) n FROM reading_visits WHERE book_id=?',
                      variables: [Variable(target)],
                    )
                    .getSingle())
                .read<int>('n');

        await tester.tap(find.byTooltip('本书伴读设置'));
        await waitForRealUi(
          tester,
          () => find.byType(CompanionSettingsPage).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        final openTemplates = find.text('模板 / 复制到其他书');
        await revealControl(tester, openTemplates);
        await tester.tap(openTemplates);
        await waitForRealUi(
          tester,
          () => find.byType(CompanionTemplatesPage).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        final template = find.widgetWithText(ListTile, entry.name);
        await revealControl(tester, template);
        await tester.tap(template);
        await tester.pumpAndSettle();
        expect(find.byType(TemplateFieldDialog), findsOneWidget);
        expect(find.text('应用“${entry.name}”'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('template-fields-reading-only')),
        );
        await tester.pumpAndSettle();
        final fieldScroll = find
            .descendant(
              of: find.byKey(const ValueKey('template-fields-list')),
              matching: find.byType(Scrollable),
            )
            .first;
        for (final field in TemplateField.values) {
          final checkbox = find.byKey(ValueKey('template-field-${field.name}'));
          await tester.scrollUntilVisible(
            checkbox,
            140,
            scrollable: fieldScroll,
          );
          await tester.pumpAndSettle();
          expect(
            tester.widget<CheckboxListTile>(checkbox).value,
            templateReadingFields.contains(field),
            reason:
                'only reading fields, including fontSize, may be selected: ${field.name}',
          );
        }
        await tester.tap(find.byKey(const ValueKey('template-fields-confirm')));
        await waitForRealUi(
          tester,
          () =>
              find.byType(CompanionTemplatesPage).evaluate().isEmpty &&
              find.byType(CompanionSettingsPage).evaluate().isNotEmpty,
          reason: 'confirming the actual template dialog must return to book settings',
        );
        await tester.pageBack();
        await waitForRealUi(
          tester,
          () {
            final readers = find.byType(ContinuousReader);
            if (readers.evaluate().length != 1 ||
                find.byType(CircularProgressIndicator).evaluate().isNotEmpty) {
              return false;
            }
            final reader = tester.widget<ContinuousReader>(readers);
            return reader.fontSize == 28 &&
                reader.options == appliedReading &&
                reader.targetOffset == beforeState.offset &&
                _bodyStyles(tester).isNotEmpty;
          },
          reason: 'the open reader must reload template layout immediately after returning from book settings',
        );
        await settleDatabase(tester);
        expect(find.byType(CompanionSettingsPage), findsNothing);
        final reader = tester.widget<ContinuousReader>(
          find.byType(ContinuousReader),
        );
        expect(reader.fontSize, 28);
        expect(reader.options, appliedReading);
        expect(reader.chapter.ordinal, beforeReader.chapter.ordinal);
        expect(reader.chapter.start, beforeReader.chapter.start);
        expect(reader.chapter.end, beforeReader.chapter.end);
        expect(reader.targetOffset, beforeState.offset);
        _expectBodyStyle(tester, appliedReading, 28);
        final state = await store.readingState(target);
        expect(state.offset, beforeState.offset);
        expect(state.chapterOrdinal, beforeState.chapterOrdinal);
        expect(state.fontSize, 28);
        expect(state.offset, isNot(sourceState.offset));
        expect(await shelf.reading(target), appliedReading);
        expect(await store.readRanges(target, 0, body.length), beforeRead);
        expect(await store.farthestReached(target), beforeReached);
        expect(beforeReached, isNot(await store.farthestReached(source)));
        expect((await ai.settings(target)).toJson(), beforeAi);
        expect((await ai.settings(target)).toJson(), targetAi.toJson());
        expect(await store.analysisOptions(target), beforeAnalysis);
        expect(await store.readRanges(source, 0, body.length), sourceRead);
        expect((await store.readingState(source)).offset, sourceState.offset);
        expect(
          (await store.readingState(source)).fontSize,
          sourceState.fontSize,
        );
        expect((await ai.settings(source)).toJson(), sourceAi.toJson());
        expect((await store.analysisOptions(source)).mode, 'full');
        expect(
          (await store
                  .customSelect(
                    'SELECT COUNT(*) n FROM reading_visits WHERE book_id=?',
                    variables: [Variable(target)],
                  )
                  .getSingle())
              .read<int>('n'),
          beforeVisits,
          reason: 'layout reload must reuse the existing reading visit',
        );
        expect(await ai.history(target), hasLength(1));
        expect((await ai.byId(old.id))!.content, '目标原有解释不可覆盖');
        expect((await store.usageTotals()).attempts, 0);
        expect(dispatches, 0);
        for (final table in ['analysis_jobs', 'reports']) {
          expect(
            (await store
                    .customSelect('SELECT COUNT(*) n FROM $table')
                    .getSingle())
                .read<int>('n'),
            0,
          );
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
      }
    },
  );
}
