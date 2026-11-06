import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/epub_navigation_scenario.dart';
import 'analysis_reader_test.dart' show screenshot;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets('native EPUB hierarchy and real internal-link round trip', (
    tester,
  ) async {
    const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
    if (output.isEmpty) throw StateError('Owned diagnostic root required');
    final root = await Directory(output).createTemp('epub-navigation-v034-'),
        key = GlobalKey();
    final store = ReaderStore(File('${root.path}/reader.sqlite'));
    try {
      final book = await prepareNavigationBook(store, root);
      final entry = (await store.books()).single;
      final hash = (await sha256.bind(File(entry.path).openRead()).first)
          .toString();
      await navigationScenario(
        tester,
        store,
        root,
        book,
        captureKey: key,
        capture: (name) => screenshot(key, '${root.path}/$name.png'),
      );
      final backup = await LibraryBackup(
        store,
        Directory('${root.path}/managed'),
        root,
      ).create(Directory('${root.path}/backup'));
      await File('${root.path}/navigation-evidence.json').writeAsString(
        jsonEncode({
          'version': '0.34.0',
          'book': book,
          'sourceSha256': hash,
          'units': entry.units,
          'backup': backup.path,
          'externalAiCalls': 0,
          'syntheticOnly': true,
        }),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    } finally {
      await store.close();
    }
  });
}
