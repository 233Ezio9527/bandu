import 'dart:io';

import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  await waitForRealUi(
    tester,
    ready,
    reason: 'Maintenance action did not finish',
  );
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  testWidgets(
    'restore preview cancels without activation; confirmation requires restart and never reuses keys',
    (tester) async {
      late Directory root;
      late ReaderStore store;
      late File archive;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('bandu-maintenance-ui-');
        final original = File(p.join(root.path, 'originals', 'one.txt'));
        await original.parent.create(recursive: true);
        await original.writeAsString('原创界面样本');
        store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
        final book = await store.addBook('测试书', original.path);
        await IdeaRepository(store).add(book, '测试点子', []);
        archive = await LibraryBackup(
          store,
          root,
          root,
        ).create(Directory(p.join(root.path, 'fixture')));
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
      });
      final saver = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: LibraryMaintenancePage(
            store: store,
            root: root,
            container: root,
            pickBackup: () async => PlatformFile(
              name: 'test.bandu',
              path: archive.path,
              size: await archive.length(),
            ),
            saveFile: (file) async {
              saver.add(await file.readAsString());
              return true;
            },
          ),
        ),
      );
      await _until(tester, () => find.text('总计').evaluate().isNotEmpty);
      final content = find
          .descendant(
            of: find.byKey(const ValueKey('maintenance-content')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('从备份恢复'),
        150,
        scrollable: content,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.ensureVisible(find.text('从备份恢复'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('从备份恢复'));
      await _until(tester, () => find.text('切换到恢复的书库？').evaluate().isNotEmpty);
      expect(find.textContaining('1 本书、1 条点子'), findsOneWidget);
      expect(find.textContaining('API 密钥需要重新填写'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await _until(
        tester,
        () =>
            find.textContaining('已取消恢复').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      await tester.runAsync(() async {
        expect((await activeLibrary(root)).path, root.path);
      });
      // Exercise the generated-file saver without a native OS dialog.
      await tester.scrollUntilVisible(
        find.text('导出 Markdown'),
        150,
        scrollable: content,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.ensureVisible(find.text('导出 Markdown'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('导出 Markdown'));
      await _until(
        tester,
        () =>
            saver.isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      expect(saver.single, contains('> 测试点子'));
      await tester.scrollUntilVisible(
        find.text('从备份恢复'),
        -150,
        scrollable: content,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.ensureVisible(find.text('从备份恢复'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('从备份恢复'));
      await _until(tester, () => find.text('确认恢复').evaluate().isNotEmpty);
      await tester.tap(find.text('确认恢复'));
      await _until(
        tester,
        () => find.textContaining('恢复已准备完成').evaluate().isNotEmpty,
      );
      await tester.runAsync(() async {
        final active = await activeLibrary(root);
        expect(active.path, isNot(root.path));
        expect(await File(p.join(root.path, 'reader.sqlite')).exists(), true);
        expect(await Directory(p.join(active.path, 'secrets')).exists(), false);
      });
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('create-backup')))
            .onPressed,
        isNull,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
