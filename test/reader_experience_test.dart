import 'dart:io';
import 'dart:convert';

import 'package:bandu_reader/core/auto_explain.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/reader_experience.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'automatic dwell cancels scrolling and blocking, resets the full delay and deduplicates',
    (tester) async {
      final calls = <SourceRange>[];
      late final AutoExplainTracker tracker;
      tracker = AutoExplainTracker((range) {
        calls.add(range);
        tracker.noteExplained(range);
      });
      addTearDown(tracker.dispose);
      void update(
        bool active, [
        SourceRange range = const SourceRange(0, 100),
      ]) => tracker.update(
        [range],
        active: active,
        delay: const Duration(seconds: 5),
        threshold: 100,
      );
      update(true);
      await tester.pump(const Duration(seconds: 4));
      expect(calls, isEmpty);
      update(false);
      await tester.pump(const Duration(seconds: 20));
      expect(calls, isEmpty);
      update(true);
      await tester.pump(const Duration(seconds: 4));
      expect(calls, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [const SourceRange(0, 100)]);
      update(false);
      update(true);
      await tester.pump(const Duration(seconds: 30));
      expect(calls.length, 1);
      update(true, const SourceRange(25, 125));
      await tester.pump(const Duration(seconds: 10));
      expect(calls.length, 1);
      update(true, const SourceRange(100, 200));
      await tester.pump(const Duration(seconds: 5));
      expect(calls.length, 2);
    },
  );
  testWidgets(
    'half-screen novelty merges previous evidence and dispatches only one continuous range',
    (tester) async {
      final calls = <SourceRange>[];
      late final AutoExplainTracker tracker;
      tracker = AutoExplainTracker((range) {
        calls.add(range);
        tracker.noteExplained(range);
      });
      addTearDown(tracker.dispose);
      tracker.noteExplained(const SourceRange(0, 100));
      tracker.update(
        [const SourceRange(40, 140)],
        active: true,
        delay: const Duration(seconds: 5),
        threshold: 50,
      );
      await tester.pump(const Duration(seconds: 6));
      expect(calls, isEmpty);
      tracker.update(
        [const SourceRange(50, 150), const SourceRange(200, 220)],
        active: true,
        delay: const Duration(seconds: 5),
        threshold: 50,
      );
      await tester.pump(const Duration(seconds: 5));
      expect(calls, [const SourceRange(50, 150)]);
      tracker.update(
        [const SourceRange(80, 180)],
        active: true,
        delay: const Duration(seconds: 5),
        threshold: 50,
      );
      await tester.pump(const Duration(seconds: 6));
      expect(calls.length, 1);
      tracker.reset();
      tracker.update(
        [const SourceRange(80, 180)],
        active: true,
        delay: const Duration(seconds: 5),
        threshold: 50,
      );
      tracker.dispose();
      await tester.pump(const Duration(seconds: 10));
      expect(calls.length, 1);
    },
  );
  testWidgets(
    'resume retries unfinished attempts and retains successful ranges',
    (tester) async {
      final calls = <SourceRange>[];
      final tracker = AutoExplainTracker(calls.add);
      addTearDown(tracker.dispose);
      void update(SourceRange range) => tracker.update(
        [range],
        active: true,
        delay: const Duration(seconds: 5),
        threshold: 100,
      );
      const first = SourceRange(0, 100);
      update(first);
      await tester.pump(const Duration(seconds: 5));
      expect(calls, [first]);
      tracker.resume(); // The first request failed before producing an explanation.
      update(first);
      await tester.pump(const Duration(seconds: 5));
      expect(calls, [first, first]);
      tracker.noteExplained(first);
      tracker.resume();
      update(first);
      await tester.pump(const Duration(seconds: 10));
      expect(calls, [first, first]);
      const next = SourceRange(100, 200);
      update(next);
      await tester.pump(const Duration(seconds: 5));
      expect(calls, [first, first, next]);
    },
  );
  testWidgets(
    'old answer completion preserves a fresh dwell for the latest viewport',
    (tester) async {
      final calls = <SourceRange>[];
      final tracker = AutoExplainTracker(calls.add);
      addTearDown(tracker.dispose);
      const first = SourceRange(0, 100), next = SourceRange(100, 200);
      void update(SourceRange range, bool active) => tracker.update(
        [range],
        active: active,
        delay: const Duration(seconds: 5),
        threshold: 100,
      );
      update(first, true);
      await tester.pump(const Duration(seconds: 5));
      expect(calls, [first]);
      update(next, false); // The old request continues as the page changes.
      await tester.pump(const Duration(seconds: 20));
      expect(calls, [first]);
      update(
        next,
        true,
      ); // The session finishes and makes the latest page ready.
      tracker.noteExplained(first);
      await tester.pump(const Duration(seconds: 4));
      expect(calls, [first]);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [first, next]);
    },
  );
  testWidgets(
    'an aborted predispatch attempt restarts dwell after a route blocks reading',
    (tester) async {
      final calls = <SourceRange>[];
      final tracker = AutoExplainTracker(calls.add);
      addTearDown(tracker.dispose);
      const range = SourceRange(0, 100);
      void update(bool active) => tracker.update(
        [range],
        active: active,
        delay: const Duration(seconds: 5),
        threshold: 100,
      );
      update(true);
      await tester.pump(const Duration(seconds: 5));
      expect(calls.length, 1);
      update(false);
      tracker.finishAttempt(range);
      await tester.pump(const Duration(seconds: 20));
      expect(calls.length, 1);
      update(true);
      await tester.pump(const Duration(seconds: 4));
      expect(calls.length, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(calls.length, 2);
    },
  );
  test(
    'defaults and validation cannot silently enable paid automatic requests',
    () {
      final value = ReaderExperience.decode(
        jsonEncode(const ReadingOptions().toJson()),
      );
      expect(value.autoEnabled, false);
      expect(value.panelExpanded, true);
      expect(value.toolbarCollapsed, false);
      expect(value.toolbarFloating, false);
      final legacy = ReaderExperience.decode(
        jsonEncode({
          'experience': {
            'toolbarCollapsed': true,
            'toolbarX': 0.12,
            'toolbarY': 0.85,
          },
        }),
      );
      expect(legacy.toolbarFloating, false);
      expect(legacy.toolbarCollapsed, true);
      expect(legacy.toolbarX, .12);
      expect(legacy.toolbarY, .85);
      expect(value.delaySeconds, 10);
      expect(value.newContent, 100);
      for (final invalid in [
        value.copyWith(delaySeconds: 0),
        value.copyWith(delaySeconds: 301),
        value.copyWith(newContent: 0),
        value.copyWith(panelSide: 'else'),
        value.copyWith(panelFraction: double.nan),
        value.copyWith(toolbarX: 2),
      ]) {
        expect(invalid.validate, throwsArgumentError);
      }
    },
  );
  test('per-book interaction and typography updates merge, survive backup, and never persist resume permission', () async {
    final root = await Directory.systemTemp.createTemp('bandu-interaction-');
    final originals = await Directory('${root.path}/originals').create();
    final file = await File('${originals.path}/book.txt').writeAsString('原创测试');
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final book = await store.addBook('书', file.path),
          other = await store.addBook('另一书', file.path);
      final shelf = ShelfRepository(store, root);
      const experience = ReaderExperience(
        autoEnabled: true,
        delaySeconds: 7,
        newContent: 50,
        panelSide: 'left',
        panelFraction: .4,
        toolbarFloating: true,
        toolbarX: .2,
        toolbarY: .1,
        chromeHidden: true,
        panelExpanded: false,
        toolbarCollapsed: true,
      );
      await shelf.saveExperience(book, experience);
      await shelf.saveReading(
        book,
        const ReadingOptions(font: 'serif', lineHeight: 2.2),
      );
      expect((await shelf.experience(book)).toJson(), experience.toJson());
      expect((await shelf.reading(book)).font, 'serif');
      await shelf.saveExperience(book, experience.copyWith(panelSide: 'top'));
      expect((await shelf.reading(book)).lineHeight, 2.2);
      expect((await shelf.experience(other)).autoEnabled, false);
      final backup = LibraryBackup(store, root, root);
      final archive = await backup.create(Directory('${root.path}/output'));
      final preview = await backup.inspect(archive);
      await backup.activate(preview);
      final restoredRoot = await activeLibrary(root),
          restored = ReaderStore(
            File('${(await activeLibrary(root)).path}/reader.sqlite'),
          );
      try {
        final copied = ShelfRepository(restored, restoredRoot);
        expect((await copied.experience(book)).panelSide, 'top');
        expect((await copied.experience(book)).chromeHidden, true);
        expect((await copied.experience(book)).panelExpanded, false);
        expect((await copied.experience(book)).toolbarCollapsed, true);
        expect((await copied.experience(book)).toolbarFloating, true);
        expect((await copied.experience(book)).autoEnabled, true);
        expect((await copied.reading(book)).font, 'serif');
        expect(
          (await copied.experience(book)).toJson().keys,
          isNot(contains('running')),
        );
      } finally {
        await restored.close();
      }
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });
}
