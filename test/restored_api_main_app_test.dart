import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/api_pool.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:bandu_reader/ui/continuous_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';
import 'reading_workflow_test.dart' show closeTestStore, settleDatabase;

class _Vault implements KeyVault {
  final values = <String, String>{};
  final written = <String>[];
  @override
  Future<String?> read(String id) async => values[id];
  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
    written.add(id);
  }

  @override
  Future<void> delete(String id) async => values.remove(id);
}

class _Request extends ChatRequest {
  _Request(this.sent);
  final void Function(ApiProfile, String, List<Map<String, String>>) sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    sent(profile, key, messages);
    yield const ChatEvent(text: '恢复后手动请求成功。', usage: 19, finish: 'stop');
  }
}

Future<T> _database<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  future.then<void>(
    (_) => done = true,
    onError: (Object _, StackTrace _) {
      done = true;
    },
  );
  await waitForRealUi(
    tester,
    () => done,
    reason: 'Real database reply must finish while both widget and isolate clocks are pumped',
  );
  return future;
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'a keyless selectively restored library opens paused, then real API and book settings permit only an explicit guarded request',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late Directory fixture, active;
      late ReaderStore source, local, restored;
      late int book;
      late String restoredProfile;
      const body = '第一章 石桥\n银狐在桥边等候旅人。\n林舟拿着地图走近石桥。';
      const oldProfile = ApiProfile(
        id: 'same',
        name: '恢复接口',
        baseUrl: 'https://example.invalid/v1',
        model: 'restored-model',
        isDefault: true,
      );
      final vault = _Vault()..values['same'] = 'local-collision-must-not-leak';
      final dispatched =
          <({String id, String key, List<Map<String, String>> messages})>[];
      var transports = 0;
      await tester.runAsync(() async {
        fixture = await Directory.systemTemp.createTemp(
          'bandu-restored-api-main-',
        );
        final incoming = await Directory('${fixture.path}/incoming').create();
        final target = await Directory('${fixture.path}/local').create();
        final original = File('${incoming.path}/originals/source.txt');
        await original.parent.create();
        await original.writeAsString(body);
        source = ReaderStore(File('${incoming.path}/reader.sqlite'));
        local = ReaderStore(File('${target.path}/reader.sqlite'));
        final ai = AiRepository(source);
        book = await source.addBook('恢复后的银狐', original.path);
        await source.addBlocks(book, [const TextBlock(0, 0, body)]);
        await source.setState(book, 'ready');
        final bytes = utf8.encode(body);
        await source.saveOriginalFingerprint(
          book,
          'source.txt',
          'txt',
          SourceFingerprint('${sha256.convert(bytes)}', bytes.length),
        );
        await ai.saveProfile(oldProfile);
        await ai.saveSettings(
          book,
          const CompanionSettings(profileId: 'same', recall: false),
        );
        final interrupted = await ai.create(
          await source.selection(book, 0, 6),
          oldProfile,
          const CompanionSettings(profileId: 'same', recall: false),
        );
        await ai.save(
          interrupted.update(content: '中断前的输出仍保留', status: 'running'),
        );
        await AiRepository(local).saveProfile(
          const ApiProfile(
            id: 'same',
            name: '本机接口',
            baseUrl: 'https://local.invalid/v1',
            model: 'local-model',
            isDefault: true,
          ),
        );
        final archive = await LibraryBackup(
          source,
          incoming,
          incoming,
        ).create(Directory('${incoming.path}/export'));
        final preview = await LibraryBackup(
          local,
          target,
          target,
        ).inspect(archive);
        expect(preview.includesCredentials, false);
        final service = SelectiveRestore(local, target, target);
        final family = (await source.bookVersion(book)).familyId;
        final review = await service.review(preview, [
          RestoreDecision(familyId: family, action: RestoreAction.copy),
        ]);
        expect(review.blockers, isEmpty);
        final merged = await service.prepare(preview, review);
        await service.activate(merged, review);
        active = await activeLibrary(target);
        expect(active.path, merged.directory);
        restored = ReaderStore(File('${active.path}/reader.sqlite'));
        final row = await restored
            .customSelect("SELECT id FROM books WHERE title='恢复后的银狐'")
            .getSingle();
        book = row.read<int>('id');
        restoredProfile = (await AiRepository(restored).settings(book))
            .profileId!;
        expect(restoredProfile, isNot('same'));
        expect(vault.values[restoredProfile], isNull);
        expect(
          (await AiRepository(restored).history(book)).single.status,
          'paused',
        );
        expect(
          (await AiRepository(restored).history(book)).single.content,
          '中断前的输出仍保留',
        );
        expect((await restored.selection(book, 0, body.length)).text, body);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await closeTestStore(tester, restored);
        await closeTestStore(tester, source);
        await closeTestStore(tester, local);
        await tester.runAsync(() => fixture.delete(recursive: true));
      });
      await tester.pumpWidget(
        BanduApp(
          store: restored,
          library: Directory('${active.path}/originals'),
          container: Directory('${fixture.path}/local'),
          vault: vault,
          requestFactory: () {
            transports++;
            return _Request(
              (p, key, messages) =>
                  dispatched.add((id: p.id, key: key, messages: messages)),
            );
          },
        ),
      );
      await waitForRealUi(
        tester,
        () => find.text('恢复后的银狐').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('恢复后的银狐'));
      await waitForRealUi(
        tester,
        () => find.byType(ContinuousReader).evaluate().isNotEmpty,
      );
      await tester.pump(const Duration(seconds: 5));
      await settleDatabase(tester);
      expect(transports, 0);
      expect(dispatched, isEmpty);
      expect((await _database(tester, restored.usageTotals())).attempts, 0);
      expect(vault.written, isEmpty);

      // An explicit attempt with the imported ID cannot borrow a colliding key.
      await tester.tap(find.byKey(const ValueKey('explain-visible')));
      await waitForRealUi(
        tester,
        () => find.textContaining('请在 API 池填写此接口的密钥').evaluate().isNotEmpty,
      );
      await settleDatabase(tester);
      expect(
        transports,
        1,
        reason: 'The explicit failed preflight may construct a request, but must never dispatch it',
      );
      expect(dispatched, isEmpty);
      expect((await _database(tester, restored.usageTotals())).attempts, 0);
      expect(
        await _database(tester, AiRepository(restored).history(book)),
        hasLength(1),
      );

      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('API 池'));
      await waitForRealUi(
        tester,
        () =>
            find.byType(ApiPoolPage).evaluate().isNotEmpty &&
            find.text('恢复接口').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('恢复接口'));
      await waitForRealUi(
        tester,
        () => find.text('编辑接口').evaluate().isNotEmpty,
      );
      final secret = find.byWidgetPredicate(
        (w) => w is TextField && w.obscureText,
      );
      await revealControl(tester, secret);
      await tester.enterText(secret, 'synthetic-new-restored-key');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await revealControl(tester, find.text('保存接口'));
      await tester.tap(find.text('保存接口'));
      await waitForRealUi(tester, () => find.text('编辑接口').evaluate().isEmpty);
      final configured = (await _database(
        tester,
        AiRepository(restored).profiles(),
      )).singleWhere((profile) => profile.id == restoredProfile);
      expect(configured.credentialRef, startsWith('credential_'));
      expect(configured.credentialStorageId, isNot(restoredProfile));
      expect(vault.written, [configured.credentialStorageId]);
      expect(
        vault.values[configured.credentialStorageId],
        'synthetic-new-restored-key',
      );
      expect(vault.values[restoredProfile], isNull);
      expect(vault.values['same'], 'local-collision-must-not-leak');
      await tester.pageBack();
      await settleDatabase(tester);
      await tester.tap(find.byTooltip('本书伴读设置'));
      await waitForRealUi(
        tester,
        () => find.byType(CompanionSettingsPage).evaluate().isNotEmpty,
      );
      final profileField = find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.decoration.labelText == '本书 API',
      );
      await waitForRealUi(tester, () => profileField.evaluate().isNotEmpty);
      await tester.tap(profileField);
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复接口 · restored-model').last);
      await tester.pumpAndSettle();
      await revealControl(tester, find.text('保存本书设置'));
      await tester.tap(find.text('保存本书设置'));
      await waitForRealUi(
        tester,
        () => find.byType(CompanionSettingsPage).evaluate().isEmpty,
      );
      await settleDatabase(tester);
      expect(
        (await _database(
          tester,
          AiRepository(restored).settings(book),
        )).profileId,
        restoredProfile,
      );
      expect(dispatched, isEmpty);
      expect(
        transports,
        1,
        reason: 'Saving a key and book binding must not start another request',
      );

      await tester.tap(find.byKey(const ValueKey('explain-visible')));
      await waitForRealUi(tester, () => dispatched.isNotEmpty);
      await settleDatabase(tester);
      expect(dispatched, hasLength(1));
      expect(dispatched.single.id, restoredProfile);
      expect(dispatched.single.key, 'synthetic-new-restored-key');
      expect(jsonEncode(dispatched.single.messages), contains('银狐在桥边等候旅人'));
      expect(
        jsonEncode(dispatched.single.messages),
        isNot(contains('local-collision')),
      );
      expect((await _database(tester, restored.usageTotals())).attempts, 1);
      final history = await _database(
        tester,
        AiRepository(restored).history(book),
      );
      expect(history, hasLength(2));
      expect(
        history.where((e) => e.content == '中断前的输出仍保留').single.status,
        'paused',
      );
      expect(
        history.where((e) => e.status == 'complete').single.content,
        '恢复后手动请求成功。',
      );
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
