import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/dispatch_profile.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/reports/controller.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/report_access_fixture.dart';

class _VersionedVault implements KeyVault, CredentialVersionedVault {
  _VersionedVault({this.blockRead, this.blockVersion});
  final int? blockRead;
  final int? blockVersion;
  final entered = Completer<void>(), release = Completer<void>();
  int reads = 0, revision = 0;
  int versionReads = 0;
  String? value = 'synthetic-old-key';
  @override
  Future<Object> credentialVersion(String id) async {
    versionReads++;
    if (versionReads == blockVersion) {
      entered.complete();
      await release.future;
    }
    return revision;
  }

  @override
  Future<String?> read(String id) async {
    final captured = value;
    reads++;
    if (reads == blockRead) {
      entered.complete();
      await release.future;
    }
    return captured;
  }

  @override
  Future<void> write(String id, String value) async {
    this.value = value;
    revision++;
  }

  @override
  Future<void> delete(String id) async {
    value = null;
    revision++;
  }
}

class _NeverTransport extends ChatRequest {
  _NeverTransport(this.sent);
  final void Function() sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    sent();
    yield const ChatEvent(text: 'unexpected', finish: 'stop');
  }
}

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      throw StateError('Fixture did not reach its gate');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final change in ['profile', 'settings']) {
    test(
      'shared per-store mutation epoch rejects $change edit during the final credential filesystem await',
      () async {
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final vault = _VersionedVault(blockVersion: 3);
        try {
          final fixture = await seedReportAccessFixture(store);
          final profile = await fixture.repository.profileForTask(
            await fixture.repository.settings(fixture.book),
            AiTask.explanation,
          );
          final credential = await captureCredential(vault, 'p');
          final pending = requireCurrentTaskCredential(
            fixture.repository,
            fixture.book,
            AiTask.explanation,
            profile,
            credential,
          );
          final rejected = expectLater(pending, throwsStateError);
          await vault.entered.future.timeout(const Duration(seconds: 5));
          final anotherRepository = AiRepository(store);
          if (change == 'profile') {
            await anotherRepository.deleteProfile('p');
          } else {
            await anotherRepository.saveSettings(
              fixture.book,
              const CompanionSettings(profileId: 'p', prompt: 'changed'),
            );
          }
          vault.release.complete();
          await rejected;
          expect((await store.usageTotals()).attempts, 0);
        } finally {
          if (!vault.release.isCompleted) vault.release.complete();
          await store.close();
        }
      },
    );
  }
  for (final change in ['replace', 'delete']) {
    test(
      'actual SystemKeyVault $change while OS decryption awaits rejects cached credential without exposing key/ciphertext',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'bandu-credential-revision-',
        );
        final values = <String, String>{},
            entered = Completer<void>(),
            release = Completer<void>();
        var encryptedCount = 0, block = true;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemKeyVault.channel, (call) async {
              if (call.method == 'encrypt') {
                final cipher = 'synthetic-cipher-${++encryptedCount}';
                values[cipher] = call.arguments as String;
                return cipher;
              }
              final plain = values[call.arguments];
              if (block) {
                block = false;
                entered.complete();
                await release.future;
              }
              return plain;
            });
        try {
          final vault = SystemKeyVault(directory);
          await vault.write('p', 'synthetic-old-key');
          final captured = captureCredential(vault, 'p');
          Object? failure;
          final rejected = expectLater(
            captured,
            throwsA(
              predicate((Object error) {
                failure = error;
                return error is StateError;
              }),
            ),
          );
          await entered.future.timeout(const Duration(seconds: 5));
          if (change == 'replace') {
            await vault.write('p', 'synthetic-new-key');
          } else {
            await vault.delete('p');
          }
          release.complete();
          await rejected;
          expect('$failure', isNot(contains('synthetic-old-key')));
          expect('$failure', isNot(contains('synthetic-cipher')));
          final fresh = await captureCredential(vault, 'p');
          expect(fresh.key, change == 'replace' ? 'synthetic-new-key' : null);
          await fresh.requireCurrent();
          await vault.write('p', 'synthetic-third-key');
          await expectLater(fresh.requireCurrent(), throwsStateError);
        } finally {
          if (!release.isCompleted) release.complete();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemKeyVault.channel, null);
          await directory.delete(recursive: true);
        }
      },
    );
  }

  test('oversized/unreadable persistent credential version rejects before decryption', () async {
    final directory = await Directory.systemTemp.createTemp(
      'bandu-credential-bounds-',
    );
    var decryptions = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemKeyVault.channel, (_) async {
          decryptions++;
          return 'must-not-read';
        });
    try {
      await File('${directory.path}/p.secret').writeAsString('x' * 65537);
      await expectLater(
        captureCredential(SystemKeyVault(directory), 'p'),
        throwsStateError,
      );
      expect(decryptions, 0);
    } finally {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemKeyVault.channel, null);
      await directory.delete(recursive: true);
    }
  });

  for (final mutation in ['key', 'credentialRef']) {
    for (final task in ['analysis', 'report']) {
      for (final stage in ['key', 'coordinator']) {
        test(
          '$task rejects $mutation replacement during $stage wait, preserves completed evidence and records no paid attempt',
          () async {
            final store = ReaderStore.forTest(NativeDatabase.memory());
            final coordinator = AiWorkCoordinator();
            final vault = _VersionedVault(
              blockRead: stage == 'key' ? (task == 'analysis' ? 2 : 1) : null,
            );
            AnalysisController? analysis;
            ReportController? reports;
            AiWorkLease? active;
            var sent = 0;
            try {
              final fixture = await seedReportAccessFixture(store);
              final before =
                  (await store
                          .customSelect(
                            "SELECT COUNT(*) n FROM analysis_outputs WHERE status='complete'",
                          )
                          .getSingle())
                      .read<int>('n');
              late int job;
              if (task == 'analysis') {
                analysis = AnalysisController(
                  fixture.repository,
                  vault,
                  coordinator: coordinator,
                  requestFactory: () => _NeverTransport(() => sent++),
                );
                job = await analysis.prepare(
                  await analysis.estimate(fixture.book),
                  mode: 'full',
                );
              } else {
                reports = ReportController(
                  fixture.repository,
                  vault,
                  coordinator: coordinator,
                  canUse: (_, _) async => true,
                  requestFactory: () => _NeverTransport(() => sent++),
                );
                job = await reports.prepare(fixture.book);
              }
              if (stage == 'coordinator') {
                active = await coordinator.acquire(background: true);
              }
              final running = task == 'analysis'
                  ? analysis!.start(job)
                  : reports!.start(job);
              if (stage == 'key') {
                await vault.entered.future.timeout(const Duration(seconds: 5));
              } else {
                await _until(
                  () =>
                      coordinator.waitingInteractive +
                          coordinator.waitingBackground ==
                      1,
                );
              }
              if (mutation == 'key') {
                await vault.write('p', 'synthetic-new-key');
              } else {
                final current = (await fixture.repository.profiles()).single;
                await fixture.repository.saveProfile(
                  ApiProfile.fromJson({
                    ...current.toJson(),
                    'credentialRef': 'synthetic_new_slot',
                  }),
                );
                expect(vault.revision, 0);
              }
              if (stage == 'key') {
                vault.release.complete();
              } else {
                active!.release();
                active = null;
              }
              await running;
              expect(sent, 0);
              expect((await store.usageTotals()).attempts, 0);
              expect(
                task == 'analysis' ? analysis!.notice : reports!.notice,
                contains(
                  mutation == 'key'
                      ? '密钥'
                      : task == 'analysis'
                      ? '解析提示词或模型已变化'
                      : '模型、提示词或防剧透设置已变化',
                ),
              );
              expect(
                (await store
                        .customSelect(
                          "SELECT COUNT(*) n FROM analysis_outputs WHERE status='complete'",
                        )
                        .getSingle())
                    .read<int>('n'),
                before,
              );
            } finally {
              active?.release();
              if (!vault.release.isCompleted) vault.release.complete();
              analysis?.pause(immediately: true);
              await analysis?.waitForIdle();
              analysis?.dispose();
              reports?.pause(immediately: true);
              await reports?.waitForIdle();
              reports?.dispose();
              await store.close();
            }
          },
        );
      }
    }
  }
}
