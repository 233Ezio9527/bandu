import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

// Business regression using plain tests, real file SQLite and
// synthetic in-memory credentials. No app, widget, socket or real API is used.
class _MemoryVault implements KeyVault {
  final _values = <String, String>{};

  @override
  Future<String?> read(String id) async => _values[id];

  @override
  Future<void> write(String id, String value) async {
    _values[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    _values.remove(id);
  }
}

class _SyntheticRequest extends ChatRequest {
  _SyntheticRequest(this.fixture);
  final _Fixture fixture;

  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    fixture.transportStreams++;
    yield const ChatEvent(attempt: 1);
    await beforeDispatch?.call();
    if (cancelled) return;
    fixture.syntheticDispatches++;
    if (fixture.failFirst && fixture.syntheticDispatches == 1) {
      throw const ChatFailure('synthetic non-cancellation failure');
    }
    yield const ChatEvent(text: 'synthetic response', usage: 7, finish: 'stop');
  }
}

class _Fixture {
  _Fixture(this.directory, this._gateAfterLedger, {this.failFirst = false}) {
    file = File('${directory.path}/reader.sqlite');
    store = ReaderStore(file);
    repository = AiRepository(store);
    coordinator = AiWorkCoordinator(
      onChanged: () {
        if (coordinator.waitingInteractive == 1 && !waiting.isCompleted) {
          waiting.complete();
        }
      },
    );
  }

  final Directory directory;
  final bool failFirst;
  final vault = _MemoryVault();
  final waiting = Completer<void>();
  final ledgerGuardEntered = Completer<void>();
  final releaseLedgerGuard = Completer<void>();
  late final File file;
  late ReaderStore store;
  late AiRepository repository;
  late final AiWorkCoordinator coordinator;
  late final CompanionSession session;
  late final int book;
  late final SourceSelection source;
  bool _gateAfterLedger;
  bool _sessionDisposed = false;
  int transportStreams = 0;
  int syntheticDispatches = 0;

  static const profile = ApiProfile(
    id: 'synthetic',
    name: 'Synthetic offline profile',
    baseUrl: 'https://example.invalid/v1',
    model: 'synthetic',
    isDefault: true,
    retries: 0,
  );
  static const settings = CompanionSettings(profileId: 'synthetic');

  static Future<_Fixture> create({
    bool failFirst = false,
    bool gateAfterLedger = false,
  }) async {
    final directory = await Directory.systemTemp.createTemp(
      'bandu-session-queued-cancel-synthetic-',
    );
    final fixture = _Fixture(directory, gateAfterLedger, failFirst: failFirst);
    fixture.book = await fixture.store.addBook(
      'Synthetic cancellation fixture',
      '${directory.path}/synthetic-source.txt',
    );
    await fixture.store.addBlocks(fixture.book, [
      const TextBlock(0, 0, 'Synthetic source for cancellation and retry.'),
    ]);
    fixture.source = await fixture.store.selection(fixture.book, 0, 16);
    await fixture.repository.saveProfile(profile);
    await fixture.repository.saveSettings(fixture.book, settings);
    await fixture.vault.write(
      profile.credentialStorageId,
      'synthetic-only-key',
    );
    fixture.session = CompanionSession(
      fixture.repository,
      fixture.vault,
      coordinator: fixture.coordinator,
      requestFactory: () => _SyntheticRequest(fixture),
      scopeCheck: (_, _) async {
        if (fixture._gateAfterLedger &&
            (await fixture.store.usageTotals(bookId: fixture.book))
                    .pendingAttempts ==
                1) {
          fixture._gateAfterLedger = false;
          fixture.ledgerGuardEntered.complete();
          await fixture.releaseLedgerGuard.future;
        }
        return true;
      },
    );
    return fixture;
  }

  Future<void> reopen() async {
    if (!_sessionDisposed) {
      session.dispose();
      _sessionDisposed = true;
    }
    await store.close();
    expect(await file.exists(), isTrue);
    expect(await file.length(), greaterThan(0));
    store = ReaderStore(file);
    repository = AiRepository(store);
  }

  Future<void> close() async {
    if (!releaseLedgerGuard.isCompleted) releaseLedgerGuard.complete();
    if (!_sessionDisposed) {
      session.dispose();
      _sessionDisposed = true;
    }
    await store.close();
    await directory.delete(recursive: true);
  }
}

void main() {
  for (final action in ['pause', 'stop', 'pauseBook']) {
    test(
      'queued cancellation persists $action status across File SQLite reopen',
      () async {
        final fixture = await _Fixture.create();
        final lease = await fixture.coordinator.acquire(background: true);
        Future<void>? running;
        try {
          running = fixture.session.explain(fixture.source, _Fixture.settings);
          await fixture.waiting.future.timeout(const Duration(seconds: 10));
          expect(fixture.session.current, isNotNull);
          final id = fixture.session.current!.id;
          expect(fixture.coordinator.waitingInteractive, 1);
          switch (action) {
            case 'pause':
              await fixture.session.stop(paused: true);
            case 'stop':
              await fixture.session.stop();
            case 'pauseBook':
              await fixture.session.pauseBook(fixture.book);
          }
          await running;
          running = null;
          expect(fixture.session.busy, isFalse);
          expect(fixture.coordinator.waitingInteractive, 0);
          expect(fixture.transportStreams, 0);
          expect(fixture.syntheticDispatches, 0);
          expect(
            await fixture.store.usageAttempts(bookId: fixture.book),
            isEmpty,
          );
          lease.release();
          await fixture.reopen();
          final durable = (await fixture.repository.byId(id))!;
          // Assert only after closing and reopening the actual file database.
          expect(durable.status, action == 'stop' ? 'stopped' : 'paused');
          expect(durable.content, isEmpty);
          expect(
            await fixture.store.usageAttempts(bookId: fixture.book),
            isEmpty,
          );
        } finally {
          await fixture.session.stop(paused: true);
          if (running != null) await running;
          lease.release();
          await fixture.close();
        }
      },
    );
  }

  test(
    'post-ledger permission guard cancellation persists paused, not failed',
    () async {
      final fixture = await _Fixture.create(gateAfterLedger: true);
      Future<void>? running;
      try {
        running = fixture.session.explain(fixture.source, _Fixture.settings);
        await fixture.ledgerGuardEntered.future.timeout(
          const Duration(seconds: 10),
        );
        final id = fixture.session.current!.id;
        await fixture.session.stop(paused: true);
        fixture.releaseLedgerGuard.complete();
        await running;
        running = null;
        expect(fixture.transportStreams, 0);
        expect(fixture.syntheticDispatches, 0);
        expect(
          (await fixture.store.usageAttempts(bookId: fixture.book))
              .single
              .state,
          'cancelled',
        );
        await fixture.reopen();
        final durable = (await fixture.repository.byId(id))!;
        expect(durable.status, 'paused');
        expect(durable.content, isEmpty);
        expect(
          (await fixture.store.usageAttempts(bookId: fixture.book))
              .single
              .state,
          'cancelled',
        );
      } finally {
        await fixture.session.stop(paused: true);
        if (!fixture.releaseLedgerGuard.isCompleted) {
          fixture.releaseLedgerGuard.complete();
        }
        if (running != null) await running;
        await fixture.close();
      }
    },
  );

  test(
    'manual regeneration after queued cancellation sends a fresh request',
    () async {
      final fixture = await _Fixture.create();
      final lease = await fixture.coordinator.acquire(background: true);
      Future<void>? running;
      try {
        running = fixture.session.explain(fixture.source, _Fixture.settings);
        await fixture.waiting.future.timeout(const Duration(seconds: 10));
        final cancelledId = fixture.session.current!.id;
        await fixture.session.stop(paused: true);
        await running;
        running = null;
        expect(fixture.syntheticDispatches, 0);
        expect(
          await fixture.store.usageAttempts(bookId: fixture.book),
          isEmpty,
        );
        lease.release();
        await fixture.session.explain(
          fixture.source,
          _Fixture.settings,
          parentId: cancelledId,
        );
        final succeededId = fixture.session.current!.id;
        expect(succeededId, isNot(cancelledId));
        expect(fixture.syntheticDispatches, 1);
        await fixture.reopen();
        final cancelled = (await fixture.repository.byId(cancelledId))!;
        final succeeded = (await fixture.repository.byId(succeededId))!;
        // The cases above own the cancellation-state oracle. This independent
        // control must still demonstrate that a later explicit request can run.
        expect(cancelled.content, isEmpty);
        expect(succeeded.parentId, cancelledId);
        expect(succeeded.status, 'complete');
        expect(succeeded.content, 'synthetic response');
        expect(
          (await fixture.store.usageAttempts(bookId: fixture.book))
              .single
              .state,
          'complete',
        );
      } finally {
        await fixture.session.stop(paused: true);
        if (running != null) await running;
        lease.release();
        await fixture.close();
      }
    },
  );

  test(
    'non-cancellation ChatFailure stays failed and manual retry succeeds',
    () async {
      final fixture = await _Fixture.create(failFirst: true);
      try {
        await fixture.session.explain(fixture.source, _Fixture.settings);
        final failedId = fixture.session.current!.id;
        final failed = (await fixture.repository.byId(failedId))!;
        expect(failed.status, 'failed');
        expect(failed.error, 'synthetic non-cancellation failure');
        expect(fixture.session.busy, isFalse);
        expect(fixture.syntheticDispatches, 1);
        await fixture.session.explain(
          fixture.source,
          _Fixture.settings,
          parentId: failedId,
        );
        final succeededId = fixture.session.current!.id;
        expect(succeededId, isNot(failedId));
        expect(fixture.session.current!.status, 'complete');
        expect(fixture.syntheticDispatches, 2);
        await fixture.reopen();
        final previous = (await fixture.repository.byId(failedId))!;
        final succeeded = (await fixture.repository.byId(succeededId))!;
        expect(previous.status, 'failed');
        expect(previous.error, 'synthetic non-cancellation failure');
        expect(succeeded.status, 'complete');
        expect(succeeded.parentId, failedId);
        expect(succeeded.content, 'synthetic response');
        final attempts = await fixture.store.usageAttempts(
          bookId: fixture.book,
        );
        expect(attempts, hasLength(2));
        expect(
          attempts.map((row) => row.state),
          containsAll(['failed', 'complete']),
        );
        expect(
          attempts.where((row) => row.state == 'complete').single.reportedTotal,
          7,
        );
      } finally {
        await fixture.close();
      }
    },
  );
}
