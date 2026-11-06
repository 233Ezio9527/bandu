import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/native.dart';

import 'helpers/epub_navigation_scenario.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'EPUB hierarchy, real link click, return and broken target fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final root = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('bandu-nav-ui-'),
        ))!;
        final store = ReaderStore.forTest(NativeDatabase.memory());
        try {
          final book = (await tester.runAsync(
            () => prepareNavigationBook(store, root),
          ))!;
          await navigationScenario(tester, store, root, book);
        } catch (e, stack) {
          debugPrint('Navigation scenario failed before teardown: $e\n$stack');
          rethrow;
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await closeTestStore(tester, store);
          await tester.runAsync(() => root.delete(recursive: true));
        }
      },
    );
  }
}
