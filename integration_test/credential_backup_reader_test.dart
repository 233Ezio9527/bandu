import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/profile_commit.dart';
import 'package:bandu_reader/ai/repository.dart';

import 'package:bandu_reader/data/backup_envelope.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show screenshot;

Future<void> _wait(WidgetTester tester, Future<bool> Function() ready) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(minutes: 3)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (await ready()) return;
  }
  throw StateError('Encrypted backup UI condition timed out');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native credential backup uses Windows secure storage only after confirmed restore',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned diagnostic output required');
      }
      const seed =
          'D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954';
      final marker =
          jsonDecode(await File('$seed/report.json').readAsString()) as Map;
      if (marker['verified'] != true ||
          marker['units'] != 20000000 ||
          marker['realRequests'] != 0) {
        throw StateError('Verified synthetic source required');
      }
      final root = await Directory(output).createTemp('credentials-v058-');
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          capture = GlobalKey();
      tester.testTextInput.register();
      try {
        final imported =
            await BookImportJob(store, Directory('${root.path}/originals')).run(
              '原始大书.txt',
              File('$seed/originals/navigation-20m.txt').openRead(),
            );
        final book = imported.bookId!;
        final original = (await store.books()).single;
        await store.saveReadingState(
          book,
          const ReadingState(offset: 26902, fontSize: 22),
        );
        await store.saveQuote(await store.selection(book, 0, 20));
        final notes = IdeaRepository(store);
        final note = await notes.add(book, '合成银狐点子，完整备份必须保留。', ['动物']);
        final run = await notes.createRun(
          bookId: book,
          kind: 'summary',
          question: '合成归纳',
          snapshot: jsonEncode({
            'notes': [
              {'id': note.id, 'body': note.body, 'excerpt': ''},
            ],
          }),
          settings: '{}',
          model: 'offline',
        );
        await notes.output(run.id, 'AI 原稿必须保留。', 'complete', '', null);
        await store.saveSummaryEdit(run.id, '人工整理版本必须保留。');
        await store.saveSummaryDraft(run.id, '尚未完成的整理草稿。');
        const credential = 'synthetic-native-credential-046';
        final sourceVault = SystemKeyVault(Directory('${root.path}/secrets'));
        const oldLogicalCredential = 'synthetic-unused-logical-slot-058';
        await sourceVault.write('synthetic046', oldLogicalCredential);
        final sourceProfile = await commitApiProfile(
          AiRepository(store),
          sourceVault,
          const ApiProfile(
            id: 'synthetic046',
            name: '合成离线接口',
            baseUrl: 'https://example.invalid',
            model: 'offline',
            isDefault: true,
          ),
          expected: null,
          newKey: credential,
        );
        expect(sourceProfile.credentialRef, startsWith('credential_'));
        expect(await sourceVault.read('synthetic046'), oldLogicalCredential);
        expect(
          await sourceVault.read(sourceProfile.credentialStorageId),
          credential,
        );
        final sourceCipher = File(
          '${root.path}/secrets/${sourceProfile.credentialStorageId}.secret',
        );
        final sourceCipherHash =
            (await sha256.bind(sourceCipher.openRead()).first).toString();
        expect(await sourceCipher.readAsString(), isNot(contains(credential)));
        final historical = await AiRepository(store).create(
          await store.selection(book, 0, 20),
          sourceProfile,
          const CompanionSettings(profileId: 'synthetic046'),
        );
        await AiRepository(store)
            .save(historical.update(content: '合成历史解释保留。', status: 'complete'));
        final saved = File('${root.path}/encrypted.bandu');
        var exported = false;
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              home: LibraryMaintenancePage(
                store: store,
                root: root,
                container: root,
                vault: sourceVault,
                pickBackup: () async => PlatformFile(
                  name: 'encrypted.bandu',
                  path: saved.path,
                  size: await saved.length(),
                ),
                saveFile: (file) async {
                  expect(await isEncryptedBackup(file), true);
                  await file.copy(saved.path);
                  exported = true;
                  return true;
                },
              ),
            ),
          ),
        );
        await _wait(tester, () async => find.text('总计').evaluate().isNotEmpty);
        await revealControl(
          tester,
          find.byKey(const ValueKey('create-credential-backup')),
        );
        await tester.tap(
          find.byKey(const ValueKey('create-credential-backup')),
        );
        await tester.pumpAndSettle();
        const password = '合成备份口令1234';
        await tester.enterText(
          find.byKey(const ValueKey('backup-password')),
          password,
        );
        await tester.enterText(
          find.byKey(const ValueKey('backup-password-confirm')),
          password,
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/password-setup.png');
        final exportWatch = Stopwatch()..start();
        await tester.tap(find.widgetWithText(FilledButton, '创建密码备份'));
        await _wait(
          tester,
          () async =>
              exported &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        exportWatch.stop();
        await revealControl(tester, find.text('从备份恢复'));
        await tester.tap(find.text('从备份恢复'));
        await _wait(
          tester,
          () async => find.text('输入备份密码').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.enterText(
          find.byKey(const ValueKey('backup-password')),
          '合成错误口令0000',
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(find.widgetWithText(FilledButton, '解锁备份'));
        await _wait(
          tester,
          () async =>
              find.textContaining('密码不正确或备份已损坏').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect((await activeLibrary(root)).path, root.path);
        await revealControl(tester, find.text('从备份恢复'));
        await tester.tap(find.text('从备份恢复'));
        await _wait(
          tester,
          () async => find.text('输入备份密码').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.enterText(
          find.byKey(const ValueKey('backup-password')),
          password,
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 200));
        final restoreWatch = Stopwatch()..start();
        await tester.tap(find.widgetWithText(FilledButton, '解锁备份'));
        await _wait(
          tester,
          () async => find.text('确认恢复').evaluate().isNotEmpty,
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.textContaining('包含 1 份 API 密钥'), findsOneWidget);
        // Inspection must not write OS-encrypted secrets to any prepared library.
        await for (final entry in Directory(
          '${root.path}/restored-libraries',
        ).list()) {
          if (entry is Directory) {
            expect(await Directory('${entry.path}/secrets').exists(), false);
          }
        }
        expect((await activeLibrary(root)).path, root.path);
        await screenshot(capture, '${root.path}/restore-preview.png');
        await tester.tap(find.text('确认恢复'));
        await _wait(
          tester,
          () async => find.textContaining('恢复已准备完成').evaluate().isNotEmpty,
        );
        restoreWatch.stop();
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/restore-ready.png');
        final restored = await activeLibrary(root);
        expect(restored.path, isNot(root.path));
        final restoredVault = SystemKeyVault(
          Directory('${restored.path}/secrets'),
        );
        final restoredStoreForCredential = ReaderStore(
          File('${restored.path}/reader.sqlite'),
        );
        late ApiProfile restoredProfile;
        try {
          restoredProfile = (await AiRepository(
            restoredStoreForCredential,
          ).profiles()).single;
        } finally {
          await restoredStoreForCredential.close();
        }
        expect(restoredProfile.id, 'synthetic046');
        expect(restoredProfile.credentialRef, startsWith('credential_'));
        expect(
          await restoredVault.read(restoredProfile.credentialStorageId),
          credential,
        );
        expect(await sourceVault.read('synthetic046'), oldLogicalCredential);
        expect(
          await sourceVault.read(sourceProfile.credentialStorageId),
          credential,
        );
        expect(
          (await sha256.bind(sourceCipher.openRead()).first).toString(),
          sourceCipherHash,
        );
        final restoredCipher = File(
          '${restored.path}/secrets/${restoredProfile.credentialStorageId}.secret',
        );
        expect(
          await restoredCipher.readAsString(),
          isNot(contains(credential)),
        );
        expect(await File('${restored.path}/credentials.bin').exists(), false);
        expect((await store.readingState(book)).offset, 26902);
        expect((await notes.run(run.id))!.content, 'AI 原稿必须保留。');
        expect((await store.usageTotals()).attempts, 0);
        final sourceSha =
            (await sha256.bind(File(original.path).openRead()).first)
                .toString();
        expect(
          sourceSha,
          '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb',
        );
        await File('${root.path}/report.json').writeAsString(
          jsonEncode({
            'verified': true,
            'schema': store.schemaVersion,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'source': original.path,
            'sourceBytes': await File(original.path).length(),
            'sourceSha256': sourceSha,
            'sourceUnits': original.units,
            'bookId': book,
            'ideaId': note.id,
            'runId': run.id,
            'encrypted': saved.path,
            'encryptedBytes': await saved.length(),
            'encryptedSha256': (await sha256.bind(saved.openRead()).first)
                .toString(),
            'publicSyntheticPassword': password,
            'restored': restored.path,
            'wrongPasswordKeptActiveLibrary': true,
            'credentialsIncluded': true,
            'credentialsCount': 1,
            'publicSyntheticCredential': credential,
            'profileId': 'synthetic046',
            'sourceCredentialRef': sourceProfile.credentialRef,
            'restoredCredentialRef': restoredProfile.credentialRef,
            'historicalExplanationId': historical.id,
            'sourceVaultPreserved': true,
            'windowsSecureVaultRoundTrip': true,
            'previewDidNotWriteSecrets': true,
            'sourceCipherSha256': sourceCipherHash,
            'restoredCipherSha256':
                (await sha256.bind(restoredCipher.openRead()).first).toString(),
            'exportMilliseconds': exportWatch.elapsedMilliseconds,
            'restoreMilliseconds': restoreWatch.elapsedMilliseconds,
            'profilePeakRssMiB': ProcessInfo.maxRss / 1048576,
          }),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
        tester.testTextInput.unregister();
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
