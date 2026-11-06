// Synthetic-only Release probe; normal entry never imports this module.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../data/reader_store.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../data/library_backup.dart';
import '../data/backup_envelope.dart';
import '../ui/epub_surface.dart';
import '../ui/library_maintenance.dart';
import 'disposal_wait.dart';

Future<void> runEncryptedBackupProbe({
  required ReaderStore store,
  bool includeCredentials = false,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required List<Element> Function() elements,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final books = await store.books();
  if (books.length != 1 || books.single.units != 20000000) {
    throw StateError('Expected one synthetic large book');
  }
  const credential = 'synthetic-memory-credential-046';
  final vault = SystemKeyVault(Directory('${root.path}/secrets'));
  if (includeCredentials) {
    await AiRepository(store).saveProfile(
      const ApiProfile(
        id: 'synthetic046',
        name: '合成离线接口',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    await vault.write('synthetic046', credential);
    if (await vault.read('synthetic046') != credential) {
      throw StateError('Synthetic vault setup failed');
    }
  }
  final source = File(books.single.path);
  final before = (await sha256.bind(source.openRead()).first).toString();
  final exports = await Directory('${root.path}/exports').create();
  final saved = <String>[];
  final exportMs = <int>[], restoreMs = <int>[];
  bool labels(Widget widget, String text) =>
      widget is Text && widget.data == text;
  bool hasText(Element element, String text) {
    var found = false;
    void visit(Element e) {
      if (labels(e.widget, text)) found = true;
      e.visitChildren(visit);
    }

    visit(element);
    return found;
  }

  Future<Element> button(String text) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 45)) {
      for (final e in elements()) {
        if (e.widget is ButtonStyleButton &&
            (e.widget as ButtonStyleButton).onPressed != null &&
            hasText(e, text)) {
          return e;
        }
      }
      await frames(const Duration(milliseconds: 100));
    }
    throw StateError('Missing encrypted probe action: $text');
  }

  Future<void> click(String text) async {
    final e = await button(text);
    (e.widget as ButtonStyleButton).onPressed!();
  }

  Future<void> idle(String notice) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(minutes: 3)) {
      final tree = elements();
      if (tree.any(
            (e) =>
                (e.widget is Text &&
                    ((e.widget as Text).data ?? '').contains(notice)) ||
                (e.widget is SelectableText &&
                    ((e.widget as SelectableText).data ?? '').contains(notice)),
          ) &&
          !tree.any((e) => e.widget is LinearProgressIndicator)) {
        return;
      }
      await frames(const Duration(milliseconds: 120));
    }
    throw StateError('Encrypted backup did not reach expected UI state');
  }

  final shelf = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  await sample('encrypted-shelf-start');
  (shelf.widget as InkWell).onTap!();
  final reader = await wait((w) => w is EpubSurface);
  await sample('encrypted-reader-open');
  const password = 'memory-encrypted-test-045';
  for (var cycle = 0; cycle < 2; cycle++) {
    final route = Navigator.of(reader).push<void>(
      MaterialPageRoute(
        builder: (_) => LibraryMaintenancePage(
          store: store,
          root: root,
          container: root,
          vault: vault,
          pickBackup: () async => PlatformFile(
            name: 'encrypted.bandu',
            path: saved.last,
            size: await File(saved.last).length(),
          ),
          saveFile: (file) async {
            if (!await isEncryptedBackup(file)) {
              throw StateError('Expected encrypted file');
            }
            final captured = await file.copy(
              '${exports.path}/encrypted-$cycle.bandu',
            );
            saved.add(captured.path);
            return true;
          },
        ),
      ),
    );
    final page = await wait((w) => w is LibraryMaintenancePage);
    await wait((w) => labels(w, '总计'));
    await sample('encrypted-maintenance-open-$cycle');
    // The maintenance list is lazy. Reveal the actual action through its scroll.
    ScrollableState? scroll;
    void findScroll(Element e) {
      if (e is StatefulElement && e.state is ScrollableState) {
        scroll = e.state as ScrollableState;
        return;
      }
      e.visitChildren(findScroll);
    }

    page.visitChildren(findScroll);
    Future<void> reveal(String text) async {
      for (var attempt = 0; attempt < 30; attempt++) {
        if (elements().any(
          (e) => e.widget is ButtonStyleButton && hasText(e, text),
        )) {
          return;
        }
        if (scroll == null) throw StateError('Missing maintenance scroll');
        scroll!.position.jumpTo(
          (scroll!.position.pixels + scroll!.position.viewportDimension * .5)
              .clamp(0, scroll!.position.maxScrollExtent),
        );
        await frames(const Duration(milliseconds: 100));
      }
      throw StateError('Maintenance action not built');
    }

    final action = includeCredentials ? '创建密码备份（包含密钥）' : '创建密码备份（无密钥）';
    await reveal(action);
    await click(action);
    final first = await wait(
      (w) => w is TextField && w.key == const ValueKey('backup-password'),
    );
    final second = await wait(
      (w) =>
          w is TextField && w.key == const ValueKey('backup-password-confirm'),
    );
    (first.widget as TextField).controller!.text = password;
    (second.widget as TextField).controller!.text = password;
    await sample('encrypted-password-ready-$cycle');
    final watch = Stopwatch()..start();
    await click('创建密码备份');
    await sample('encrypted-export-active-$cycle');
    await idle('已保存。');
    exportMs.add(watch.elapsedMilliseconds);
    await sample('encrypted-export-complete-$cycle');
    await reveal('从备份恢复');
    await click('从备份恢复');
    final unlock = await wait(
      (w) => w is TextField && w.key == const ValueKey('backup-password'),
    );
    (unlock.widget as TextField).controller!.text = password;
    watch
      ..reset()
      ..start();
    await click('解锁备份');
    await sample('encrypted-unlock-active-$cycle');
    await button('确认恢复');
    restoreMs.add(watch.elapsedMilliseconds);
    if (includeCredentials) {
      await for (final entry in Directory(
        '${root.path}/restored-libraries',
      ).list()) {
        if (entry is Directory &&
            await Directory('${entry.path}/secrets').exists()) {
          throw StateError('Cancelled preview installed credentials');
        }
      }
      if (await vault.read('synthetic046') != credential) {
        throw StateError('Source credential changed');
      }
    }
    await sample('encrypted-restore-preview-$cycle');
    await click('取消');
    await idle('已取消恢复');
    await sample('encrypted-restore-cancelled-$cycle');
    Navigator.of(page).pop();
    await route;
    await waitForDiagnosticDisposal(
      root: Navigator.of(reader).context as Element,
      matches: (w) => w is LibraryMaintenancePage,
      frames: frames,
    );
    await sample('encrypted-maintenance-closed-$cycle');
  }
  if ((await activeLibrary(root)).path != root.path ||
      (await store.usageTotals()).attempts != 0) {
    throw StateError('Probe activated or spent requests');
  }
  final back = await wait(
    (w) => w is IconButton && w.tooltip == '返回书架' && w.onPressed != null,
  );
  (back.widget as IconButton).onPressed!();
  await wait((w) => w is InkWell && w.key == const ValueKey('shelf-open-1'));
  await sample('encrypted-shelf-idle');
  final after = (await sha256.bind(source.openRead()).first).toString();
  if (before != after) throw StateError('Source changed');
  await File('${root.path}/encrypted-backup-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'cycles': 2,
      'credentialsIncluded': includeCredentials,
      if (includeCredentials) 'publicSyntheticCredential': credential,
      if (includeCredentials) 'profileId': 'synthetic046',
      'previewDidNotWriteSecrets': true,
      'realApiRequests': 0,
      'sourceBytes': await source.length(),
      'sourceSha256': after,
      'exports': saved,
      'exportMilliseconds': exportMs,
      'restoreMilliseconds': restoreMs,
      'cancelKeptOriginalLibrary': true,
      'publicSyntheticPassword': password,
      'callbackActionsNotPhysicalGestures': true,
    }),
  );
}
