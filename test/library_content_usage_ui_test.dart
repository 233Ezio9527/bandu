import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show closeTestStore;

void main() {
  testWidgets(
    'maintenance distinguishes physical total from current/old/trash content payloads at narrow width',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 680));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late Directory root;
      late ReaderStore store;
      await tester.runAsync(() async {
        final parent = await Directory('D:/codex-toolchains/temp/bandu')
            .create(recursive: true);
        root = await parent.createTemp('library-content-ui-v058-');
        final source = File('${root.path}/originals/synthetic.txt');
        await source.parent.create();
        await source.writeAsString('本地合成正文。');
        store = ReaderStore(File('${root.path}/reader.sqlite'));
        final book = await store.addBook('分类界面样本', source.path);
        await store.addBlocks(book, [const TextBlock(0, 0, '本地合成正文。')]);
        await store.setState(book, 'ready');
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => root.delete(recursive: true));
      });
      await tester.pumpWidget(
        MaterialApp(
          home: LibraryMaintenancePage(
            store: store,
            root: root,
            container: root,
            pickBackup: () async => null,
            saveFile: (_) async => false,
          ),
        ),
      );
      await waitForRealUi(
        tester,
        () => find.text('总计').evaluate().isNotEmpty,
        reason: 'Physical and content accounting did not finish',
      );
      final scroll = find
          .descendant(
            of: find.byKey(const ValueKey('maintenance-content')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('library-content-heading')),
        150,
        scrollable: scroll,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('library-content-heading')),
      );
      expect(find.textContaining('不与磁盘总计相加'), findsOneWidget);
      for (final category in ['解析资料', '解释与聊天版本', '灵感与历史', '报告']) {
        final key = find.byKey(ValueKey('library-content-$category'));
        await tester.scrollUntilVisible(key, 120, scrollable: scroll);
        await tester.ensureVisible(key);
        final row = tester.widget<ListTile>(key);
        expect((row.title! as Text).data, category);
        expect((row.subtitle! as Text).data, contains('保留旧版'));
        expect((row.subtitle! as Text).data, contains('回收站'));
        expect((row.subtitle! as Text).data, contains('全库公共记录'));
      }
      expect(tester.takeException(), isNull);
    },
  );
}
