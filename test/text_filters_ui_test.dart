import 'dart:ui' show PointerDeviceKind;
import 'dart:async';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/ui/text_filter_library.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/data/filter_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('background cancels preview and ignores its late completion', (
    tester,
  ) async {
    final pending = Completer<FilterPreviewResult>();
    var cancelled = 0;
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: TextFilterLibrary(
          loadRules: () async => [const TextFilterRule('广告')],
          saveRules: (_) async {},
          canMutate: () => true,
          preview: (r, c, p) => pending.future,
          cancelPreview: () => cancelled++,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('预览全书命中'));
    await tester.tap(find.text('预览全书命中'));
    await tester.pump();
    expect(find.text('取消预览'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    expect(cancelled, 1);
    pending.complete(const FilterPreviewResult([999], [], 1000));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('filter-preview-result')), findsNothing);
    expect(find.textContaining('999'), findsNothing);
  });
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets(
        'filter library edit, disable, remove and save at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          var rules = [const TextFilterRule('已有广告')];
          var saves = 0;
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Scaffold(
                body: Builder(
                  builder: (c) => TextButton(
                    onPressed: () => Navigator.push<void>(
                      c,
                      MaterialPageRoute(
                        builder: (_) => MediaQuery(
                          data: MediaQuery.of(c).copyWith(
                            viewInsets: const EdgeInsets.only(bottom: 160),
                          ),
                          child: TextFilterLibrary(
                            initialText: '故事已有广告结尾',
                            loadRules: () async => rules,
                            canMutate: () => true,
                            saveRules: (v) async {
                              rules = v;
                              saves++;
                            },
                          ),
                        ),
                      ),
                    ),
                    child: const Text('打开过滤库'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开过滤库'));
          await tester.pumpAndSettle();
          Future<void> reveal(Finder target) async {
            final scrollable = find.byType(Scrollable).first;
            tester.state<ScrollableState>(scrollable).position.jumpTo(0);
            await tester.pumpAndSettle();
            await tester.scrollUntilVisible(
              target,
              120,
              scrollable: scrollable,
            );
            await tester.pumpAndSettle();
          }

          await reveal(find.text('故事结尾'));
          expect(find.text('故事结尾'), findsOneWidget);
          await reveal(find.byKey(const ValueKey('filter-text')));
          await tester.enterText(
            find.byKey(const ValueKey('filter-text')),
            '新增广告',
          );
          await reveal(find.text('添加到过滤库'));
          await tester.tap(find.text('添加到过滤库'));
          await tester.pumpAndSettle();
          expect(saves, 0);
          await reveal(find.text('规则 1'));
          await tester.tap(find.byType(SwitchListTile).first);
          await tester.pumpAndSettle();
          await reveal(find.byTooltip('移除规则 2'));
          await tester.tap(find.byTooltip('移除规则 2'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('移除规则'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('撤销'));
          await tester.pumpAndSettle();
          await reveal(find.text('保存并应用过滤'));
          await tester.tap(find.text('保存并应用过滤'));
          await tester.pumpAndSettle();
          expect(saves, 1);
          expect(rules.length, 2);
          expect(rules.first.enabled, false);
          expect(rules.last.text, '新增广告');
          expect(tester.takeException(), isNull);
        },
      );
      testWidgets(
        'filter preview confirmation, unread folding and edit invalidation at $size / $platform',
        (tester) async {
          await tester.binding.setSurfaceSize(size);
          addTearDown(() => tester.binding.setSurfaceSize(null));
          var rules = [const TextFilterRule('广告链接')];
          var saves = 0, previews = 0;
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Scaffold(
                body: Builder(
                  builder: (c) => TextButton(
                    onPressed: () => Navigator.push<void>(
                      c,
                      MaterialPageRoute(
                        builder: (_) => MediaQuery(
                          data: MediaQuery.of(c).copyWith(
                            viewInsets: const EdgeInsets.only(bottom: 160),
                          ),
                          child: TextFilterLibrary(
                            loadRules: () async => rules,
                            canMutate: () => true,
                            saveRules: (r) async {
                              rules = r;
                              saves++;
                            },
                            preview: (r, cancelled, progress) async {
                              previews++;
                              progress(10, 20);
                              return FilterPreviewResult(
                                [1, 2],
                                [
                                  const FilterPreviewExample(
                                    0,
                                    SourceSelection(1, 0, 2, '已读'),
                                    true,
                                  ),
                                  const FilterPreviewExample(
                                    1,
                                    SourceSelection(1, 10, 14, '未读机密'),
                                    false,
                                  ),
                                ],
                                20,
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开'));
          await tester.pumpAndSettle();
          Future<void> reveal(Finder target) async {
            final scrollable = find.byType(Scrollable).first;
            tester.state<ScrollableState>(scrollable).position.jumpTo(0);
            await tester.pumpAndSettle();
            await tester.scrollUntilVisible(
              target,
              120,
              scrollable: scrollable,
            );
            await tester.pumpAndSettle();
          }

          await tester.enterText(
            find.byKey(const ValueKey('filter-text')),
            '另一广告',
          );
          await reveal(find.text('添加到过滤库'));
          await tester.tap(find.text('添加到过滤库'));
          await tester.pumpAndSettle();
          await reveal(find.text('保存并应用过滤'));
          await tester.tap(find.text('保存并应用过滤'));
          await tester.pumpAndSettle();
          expect(saves, 0);
          expect(rules.length, 1);
          await reveal(find.text('预览全书命中'));
          await tester.tap(find.text('预览全书命中'));
          await tester.pumpAndSettle();
          expect(previews, 1);
          expect(find.text('未读机密'), findsNothing);
          await reveal(find.text('未读明细已折叠 · 主动查看'));
          await tester.tap(find.text('未读明细已折叠 · 主动查看'));
          await tester.pumpAndSettle();
          expect(find.text('未读机密'), findsNothing);
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('未读明细已折叠 · 主动查看'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('查看明细'));
          await tester.pumpAndSettle();
          await reveal(find.text('未读机密'));
          expect(find.text('未读机密'), findsOneWidget);
          await reveal(find.byTooltip('编辑规则 2'));
          await tester.tap(find.byTooltip('编辑规则 2'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(TextField),
            ),
            '第三广告',
          );
          await tester.ensureVisible(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.widgetWithText(CheckboxListTile, '英文区分大小写'),
            ),
          );
          await tester.tap(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.widgetWithText(CheckboxListTile, '英文区分大小写'),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('保存这条规则'));
          await tester.pumpAndSettle();
          await reveal(find.text('保存并应用过滤'));
          await tester.tap(find.text('保存并应用过滤'));
          await tester.pumpAndSettle();
          expect(saves, 0);
          await reveal(find.text('预览全书命中'));
          await tester.tap(find.text('预览全书命中'));
          await tester.pumpAndSettle();
          await reveal(find.text('保存并应用过滤'));
          await tester.tap(find.text('保存并应用过滤'));
          await tester.pumpAndSettle();
          expect(saves, 1);
          expect(rules.last.text, '第三广告');
          expect(rules.last.caseSensitive, false);
          expect(previews, 2);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
  testWidgets(
    'filtered paragraph native selection and clipboard retain canonical source coordinates',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const raw = '银狐广告链接走过石桥。\n\n旅人广告链接读信归来。';
      final policy = TextFilterPolicy([const TextFilterRule('广告链接')]);
      final window = ReadingWindow(3, [
        const TextBlock(0, 4096, raw),
      ], hidden: policy.hidden(raw, start: 4096));
      SourceSelection? selected;
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': copied != null};
          }
          return null;
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: Scaffold(
            body: EpubSurface(
              window: window,
              fontSize: 20,
              onSelection: (s) => selected = s,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final paras = tester
          .renderObjectList<RenderParagraph>(find.byType(RichText))
          .where(
            (r) =>
                r.text.toPlainText().contains('银狐') ||
                r.text.toPlainText().contains('旅人'),
          )
          .toList();
      expect(paras.length, 2);
      expect(paras.first.text.toPlainText(), isNot(contains('广告')));
      Offset point(RenderParagraph p, int offset) => p.localToGlobal(
        p.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
            const Offset(0, 12),
      );
      final a = point(paras.first, 0),
          b = point(paras.last, raw.length - raw.indexOf('旅人'));
      final gesture = await tester.startGesture(
        a,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(b);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(selected, isNotNull);
      expect(selected!.start, 4096);
      expect(selected!.end, 4096 + raw.length);
      expect(selected!.text, raw);
      expect(selected!.displayText, '银狐走过石桥。\n\n旅人读信归来。');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(copied, selected!.displayText);
      final state = tester.state<EpubSurfaceState>(find.byType(EpubSurface));
      final visible = state.visibleRanges(const Rect.fromLTWH(0, 0, 900, 700));
      for (final h in window.hidden) {
        expect(visible.any((r) => r.start < h.end && r.end > h.start), false);
      }
    },
  );
  testWidgets('fully filtered window keeps a bounded layout placeholder', (
    tester,
  ) async {
    const raw = '广告链接\n\n广告链接';
    final policy = TextFilterPolicy([const TextFilterRule('广告链接')]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EpubSurface(
            window: ReadingWindow(1, [
              const TextBlock(0, 0, raw),
            ], hidden: policy.hidden(raw)),
            fontSize: 20,
            onSelection: (_) {},
            embedded: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('本段内容已过滤'), findsOneWidget);
    expect(tester.getSize(find.text('本段内容已过滤')).height, greaterThan(0));
  });
}
