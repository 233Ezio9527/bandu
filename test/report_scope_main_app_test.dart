import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/report_coverage_page.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

class _NoKeys implements KeyVault {
  int reads = 0;
  @override
  Future<String?> read(String id) async {
    reads++;
    throw StateError('Local report coverage must not read credentials');
  }

  @override
  Future<void> write(String id, String value) async =>
      throw StateError('No credential changes');
  @override
  Future<void> delete(String id) async =>
      throw StateError('No credential changes');
}

/// Delay only delivery of the real stored reading snapshot. This makes the
/// resumed reader's visibility callback precede main's settings-return reload;
/// no source, permission, position or report callback is substituted.
class _DelayedReadingStore extends ReaderStore {
  _DelayedReadingStore() : super.forTest(NativeDatabase.memory());
  Completer<void>? entered, release;
  bool _hold = false;

  void holdNextSnapshot() {
    entered = Completer<void>();
    release = Completer<void>();
    _hold = true;
  }

  @override
  Future<ReadingState> readingState(int bookId) async {
    final stored = await super.readingState(bookId);
    if (_hold) {
      _hold = false;
      entered!.complete();
      await release!.future;
    }
    return stored;
  }
}

List<SourceRange> _realVisible(WidgetTester tester) {
  final reader = tester.widget<ContinuousReader>(find.byType(ContinuousReader));
  final viewport = tester.getRect(find.byKey(const ValueKey('chapter-scroll')));
  return mergeRanges([
    for (final surface in tester.stateList<EpubSurfaceState>(
      find.byType(EpubSurface),
    ))
      ...surface.visibleRanges(
        viewport,
        occlusions: reader.occlusions?.call() ?? const [],
      ),
  ]);
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final scenario in ['compact', 'wide', 'settings-return']) {
    final compact = scenario == 'compact';
    testWidgets(
      'actual main report coverage after retreat with $scenario preserves the actual position and visible scope',
      (tester) async {
        await tester.binding.setSurfaceSize(
          compact ? const Size(393, 650) : const Size(1600, 1000),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = _DelayedReadingStore();
        final vault = _NoKeys();
        var requests = 0;
        // The wide, small-font case must still overflow the viewport so its
        // real saved anchor can be restored away from the chapter start.
        const bodyUnits = 24000;
        // No whitespace, hidden markup or images: each eligible UTF-16 unit
        // must contribute exactly one unit to the real coverage screen.
        final body = List.generate(
          bodyUnits,
          (i) => String.fromCharCode(0x4e00 + i % 200),
        ).join();
        final book = await store.addBook(
          '回退后的报告范围',
          '/synthetic-report-scope.txt',
        );
        await store.addBlocks(book, [
          for (var offset = 0; offset < bodyUnits; offset += 4096)
            TextBlock(
              offset ~/ 4096,
              offset,
              body.substring(offset, (offset + 4096).clamp(0, bodyUnits)),
            ),
        ]);
        await store.addChapters(book, [
          const ChapterEntry('当前章', '', 0, bodyUnits),
        ]);
        await store.setState(book, 'ready');
        await store.markRead(book, [const SourceRange(0, 1000)]);
        final font = compact ? 32.0 : 14.0;
        await store.saveReadingState(
          book,
          ReadingState(offset: 1000, fontSize: font, chapterOrdinal: 0),
          recordRead: false,
        );
        await store.saveReadingState(
          book,
          ReadingState(offset: 500, fontSize: font, chapterOrdinal: 0),
          recordRead: false,
        );
        await ShelfRepository(store, Directory.systemTemp).saveReading(
          book,
          ReadingOptions(
            margin: 8,
            lineHeight: compact ? 2.6 : 1.2,
            paragraphGap: 0,
            firstLineIndent: 0,
          ),
        );
        await AiRepository(store).saveSettings(
          book,
          const CompanionSettings(
            strict: true,
            historicalRead: false,
            recall: false,
          ),
        );
        await store.saveAnalysisOptions(book, 'none', '');
        try {
          await tester.pumpWidget(
            BanduApp(
              store: store,
              library: Directory.systemTemp,
              platform: TargetPlatform.windows,
              vault: vault,
              requestFactory: () {
                requests++;
                throw StateError('Report coverage must not create a request');
              },
            ),
          );
          await waitForRealUi(
            tester,
            () => find.text('回退后的报告范围').evaluate().isNotEmpty,
          );
          await tester.tap(find.text('回退后的报告范围'));
          await waitForRealUi(tester, () {
            if (find.byType(ContinuousReader).evaluate().isEmpty ||
                find.byType(EpubSurface).evaluate().isEmpty) {
              return false;
            }
            final ranges = _realVisible(tester);
            return ranges.isNotEmpty &&
                ranges.first.start > 0 &&
                ranges.first.start < 1000 &&
                ranges.any((range) => range.start <= 500 && range.end > 500);
          });
          // Finish the current post-frame visibility notification without
          // allowing the two-second stable-read timer to advance.
          await tester.pump();
          final visible = _realVisible(tester);
          expect(visible.first.start, inExclusiveRange(0, 1000));
          expect(
            visible.any((range) => range.start <= 500 && range.end > 500),
            true,
            reason: 'the actual restored glyph viewport must contain the saved 500-unit anchor; its first glyph is line-width dependent',
          );
          expect(
            tester
                .widget<ContinuousReader>(find.byType(ContinuousReader))
                .targetOffset,
            500,
          );
          expect((await store.readingState(book)).offset, 500);
          expect(await store.readRanges(book, 0, bodyUnits), [
            const SourceRange(0, 1000),
          ]);
          final position = visible.first.start;
          // An independent integer-unit union is the expectation. The test
          // never supplies allowedRanges or substitutes ReportController.
          final expected = <int>{
            for (var unit = 0; unit < position && unit < 1000; unit++) unit,
            for (final range in visible)
              for (var unit = range.start; unit < range.end; unit++) unit,
          };
          expect(expected.length, greaterThan(0));
          expect(expected.length, lessThan(bodyUnits));
          if (compact) {
            expect(visible.last.end, lessThan(1000));
            expect(
              expected.length,
              lessThan(1000),
              reason: 'old merged [0,1000] must be clipped at the current reading position',
            );
          } else {
            expect(visible.any((range) => range.end > 1000), true);
            expect(
              expected.length,
              greaterThan(1000),
              reason:
                  'actual visible, not-yet-stable text must still be eligible',
            );
            expect(
              (await store.readRanges(
                book,
                1000,
                bodyUnits,
              )).where((range) => range.end > 1000 && range.start < bodyUnits),
              isEmpty,
              reason: 'the bounded predecessor query may include [0,1000], but no unit beyond 1000 has been recorded read',
            );
          }
          final before = await store.readingState(book);

          if (scenario == 'settings-return') {
            await tester.tap(find.byTooltip('本书伴读设置'));
            await waitForRealUi(
              tester,
              () =>
                  find.byType(CompanionSettingsPage).evaluate().isNotEmpty &&
                  find
                      .byKey(const ValueKey('strict-spoilers'))
                      .evaluate()
                      .isNotEmpty,
            );
            store.holdNextSnapshot();
            await tester.pageBack();
            await waitForRealUi(
              tester,
              () => store.entered!.isCompleted,
              reason: 'main must await the actual persisted reading snapshot on return',
            );
            await tester.pump(const Duration(milliseconds: 200));
            expect(
              _realVisible(tester),
              visible,
              reason: 'returning without a layout edit restores the same real glyph viewport',
            );
            store.release!.complete();
            for (var i = 0; i < 3; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 20)),
              );
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(find.byType(CompanionSettingsPage), findsNothing);
            expect(await store.readRanges(book, 0, bodyUnits), [
              const SourceRange(0, 1000),
            ]);
          }

          // Enter the real menu immediately. No two-second dwell is pumped:
          // entering the report route stops the actual reader's read tracker.
          await tester.tap(find.byTooltip('更多'));
          await tester.pumpAndSettle();
          final entry = find.text('深度拆书报告');
          await tester.ensureVisible(entry);
          await tester.pumpAndSettle();
          expect(entry.hitTestable(), findsOneWidget);
          await tester.tap(entry);
          await waitForRealUi(
            tester,
            () =>
                find.byType(ReportsPage).evaluate().isNotEmpty &&
                find
                    .byKey(const ValueKey('report-coverage-open'))
                    .evaluate()
                    .isNotEmpty,
          );
          final coverage = find.byKey(const ValueKey('report-coverage-open'));
          await revealControl(tester, coverage);
          await tester.tap(coverage);
          await waitForRealUi(
            tester,
            () =>
                find.byType(ReportCoverageScreen).evaluate().isNotEmpty &&
                find
                    .byKey(const ValueKey('report-coverage-summary'))
                    .evaluate()
                    .isNotEmpty,
            reason: 'Actual main ReportController must receive its reading permission snapshot',
          );
          final summary = tester
              .widget<Text>(
                find.byKey(const ValueKey('report-coverage-summary')),
              )
              .data!;
          expect(
            summary,
            '当前允许的可解析原文 ${expected.length} 单元 · 有效资料覆盖 0 · 还缺 ${expected.length}',
          );
          expect(
            find.byKey(const ValueKey('report-coverage-error')),
            findsNothing,
          );
          final item = tester.widget<ListTile>(
            find.byKey(const ValueKey('report-coverage-chapter-0')),
          );
          expect(
            (item.subtitle! as Text).data,
            contains('还缺 ${expected.length} 单元'),
          );
          expect(await store.readRanges(book, 0, bodyUnits), [
            const SourceRange(0, 1000),
          ]);
          expect((await store.readingState(book)).offset, before.offset);
          expect(
            (await store.readingState(book)).chapterOrdinal,
            before.chapterOrdinal,
          );
          expect(vault.reads, 0);
          expect(requests, 0);
          expect((await store.usageTotals()).attempts, 0);
          expect(await store.reports(book), isEmpty);
          expect(await AiRepository(store).history(book), isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          final release = store.release;
          if (release != null && !release.isCompleted) release.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
        }
      },
    );
  }
}
