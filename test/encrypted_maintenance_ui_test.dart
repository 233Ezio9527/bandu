import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';

import 'package:bandu_reader/data/backup_envelope.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore;

Future<void> _wait(WidgetTester tester, bool Function() ready) =>
    waitForRealUi(tester, ready, timeout: const Duration(seconds: 45));

class _UnreadVault implements KeyVault {
  @override
  Future<String?> read(String id) async =>
      throw StateError('no-key export read a key');
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('no-key restore wrote a key');
  @override
  Future<void> delete(String id) async =>
      throw StateError('no-key path deleted a key');
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'encrypted export, unlock cancellation, wrong password and validated restore preserve active data',
    (tester) async {
      late Directory root;
      late ReaderStore store;
      late File captured;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp(
          'bandu-encrypted-maintenance-',
        );
        final source = File('${root.path}/originals/book.txt');
        await source.parent.create(recursive: true);
        await source.writeAsString('合成备份原文');
        store = ReaderStore(File('${root.path}/reader.sqlite'));
        final book = await store.addBook('银狐', source.path);
        await IdeaRepository(store).add(book, '不能丢失的原始点子', []);
        await AiRepository(store).saveProfile(
          const ApiProfile(
            id: 'one',
            name: '合成接口',
            baseUrl: 'https://example.invalid',
            model: 'offline',
            isDefault: true,
          ),
        );
        captured = File('${root.path}/captured.bandu');
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, store);
        await tester.runAsync(() => root.delete(recursive: true));
      });
      var saved = false;
      await tester.pumpWidget(
        MaterialApp(
          home: LibraryMaintenancePage(
            store: store,
            root: root,
            container: root,
            vault: _UnreadVault(),
            pickBackup: () async => PlatformFile(
              name: 'captured.bandu',
              path: captured.path,
              size: await captured.length(),
            ),
            saveFile: (file) async {
              expect(await isEncryptedBackup(file), true);
              await file.copy(captured.path);
              saved = true;
              return true;
            },
          ),
        ),
      );
      await _wait(tester, () => find.text('总计').evaluate().isNotEmpty);
      await revealControl(
        tester,
        find.byKey(const ValueKey('create-encrypted-backup')),
      );
      await tester.tap(find.byKey(const ValueKey('create-encrypted-backup')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('backup-password')),
        '合成备份口令1234',
      );
      await tester.enterText(
        find.byKey(const ValueKey('backup-password-confirm')),
        '合成备份口令1234',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '创建密码备份'));
      await _wait(
        tester,
        () => saved && find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      await tester.runAsync(() async {
        expect(await isEncryptedBackup(captured), true);
        expect((await activeLibrary(root)).path, root.path);
        expect((await store.usageTotals()).attempts, 0);
      });
      Future<void> openRestore() async {
        await revealControl(tester, find.text('从备份恢复'));
        await tester.tap(find.text('从备份恢复'));
        await _wait(tester, () => find.text('输入备份密码').evaluate().isNotEmpty);
        await tester.pump(const Duration(milliseconds: 350));
      }

      await openRestore();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await _wait(
        tester,
        () =>
            find.textContaining('已取消解锁').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      await openRestore();
      await tester.enterText(
        find.byKey(const ValueKey('backup-password')),
        '合成错误口令0000',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.widgetWithText(FilledButton, '解锁备份'));
      await _wait(
        tester,
        () =>
            find.textContaining('密码不正确或备份已损坏').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      await tester.runAsync(() async {
        expect((await activeLibrary(root)).path, root.path);
      });
      await openRestore();
      await tester.enterText(
        find.byKey(const ValueKey('backup-password')),
        '合成备份口令1234',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.widgetWithText(FilledButton, '解锁备份'));
      await _wait(tester, () => find.text('确认恢复').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.textContaining('1 本书、1 条点子'), findsOneWidget);
      await tester.tap(find.text('确认恢复'));
      await _wait(
        tester,
        () => find.textContaining('恢复已准备完成').evaluate().isNotEmpty,
      );
      await tester.runAsync(() async {
        final active = await activeLibrary(root);
        expect(active.path, isNot(root.path));
        final copy = ReaderStore(File('${active.path}/reader.sqlite'));
        try {
          expect((await IdeaRepository(copy).list()).single.body, '不能丢失的原始点子');
          expect((await IdeaRepository(store).list()).single.body, '不能丢失的原始点子');
          expect(await Directory('${active.path}/secrets').exists(), false);
        } finally {
          await copy.close();
        }
      });
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
