import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/ideas/discussion_draft.dart';
import 'package:bandu_reader/ideas/reply_identity.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'helpers/real_ui_wait.dart';
import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;

class _Offline extends ChatRequest {
  _Offline(this.sent);
  final List<List<Map<String, String>>> sent;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await beforeDispatch?.call();
    if (cancelled) return;
    sent.add(messages);
    yield const ChatEvent(text: 'synthetic discussion answer', finish: 'stop');
  }
}

void main() {
  testWidgets(
    'a portable missing discussion parent cannot borrow a later restored run identity',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-missing-parent-reuse-'),
      ))!;
      final localRoot = Directory('${temp.path}/local'),
          incomingRoot = Directory('${temp.path}/incoming');
      late ReaderStore local, incoming;
      ReaderStore? merged;
      final sessions = <IdeaSession>[];
      final sent = <List<Map<String, String>>>[];
      try {
        late ({Idea note, IdeaRun run}) existing, source;
        late DiscussionReplyDraft copiedDraft;
        late Idea copied;
        late IdeaSession session;
        late IdeaRun later;
        late int usageBefore;
        await tester.runAsync(() async {
          await localRoot.create();
          await incomingRoot.create();
          local = ReaderStore(File('${localRoot.path}/reader.sqlite'));
          incoming = ReaderStore(File('${incomingRoot.path}/reader.sqlite'));
          Future<({Idea note, IdeaRun run})> seed(
            ReaderStore store,
            Directory root,
            String title,
          ) async {
            final file = File('${root.path}/originals/source.txt');
            await file.parent.create();
            await file.writeAsString('owned synthetic source $title');
            final book = await store.addBook(title, file.path);
            await store.addBlocks(book, [
              TextBlock(0, 0, 'owned synthetic source $title'),
            ]);
            await store.setState(book, 'ready');
            final notes = IdeaRepository(store), ai = AiRepository(store);
            await ai.saveProfile(
              const ApiProfile(
                id: 'one',
                name: 'synthetic',
                baseUrl: 'https://example.invalid',
                model: 'offline',
                isDefault: true,
              ),
            );
            final note = await notes.add(book, title, []);
            final session = IdeaSession(
              notes,
              ai,
              MemoryVault()..values['one'] = 'synthetic-only',
              checkSource: (_, _) async {},
              scopeRevision: () => 0,
              available: () => true,
              requestFactory: () => _Offline(sent),
            );
            sessions.add(session);
            await session.discuss(note);
            return (note: note, run: session.current!);
          }

          existing = await seed(local, localRoot, 'local');
          source = await seed(incoming, incomingRoot, 'incoming');
          await IdeaRepository(incoming).saveDraft(
            'reply:${source.note.id}',
            const DiscussionReplyDraft(
              'old text whose parent was missing',
              parentId: 999,
              identity: ReplyDraftIdentity(
                parentCreated: 'missing-original-created',
              ),
            ).encode(),
          );
          final backup = LibraryBackup(local, localRoot, localRoot);
          final archive = await LibraryBackup(
            incoming,
            incomingRoot,
            incomingRoot,
          ).create(Directory('${incomingRoot.path}/export'));
          final preview = await backup.inspect(archive);
          final full = ReaderStore(File('${preview.directory}/reader.sqlite'));
          try {
            final originalDraft = DiscussionReplyDraft.decode(
              await IdeaRepository(full).draft('reply:${source.note.id}'),
            );
            expect(originalDraft.parentId, 999);
            expect(originalDraft.unavailable, true);
            expect(
              originalDraft.identity.parentCreated,
              'missing-original-created',
            );
            expect(await IdeaRepository(full).run(999), isNull);
          } finally {
            await full.close();
          }
          final restore = SelectiveRestore(local, localRoot, localRoot);
          final review = await restore.review(preview, [
            RestoreDecision(
              familyId: (await incoming.bookVersion(source.note.bookId))
                  .familyId,
              action: RestoreAction.copy,
            ),
          ]);
          expect(review.canPrepare, true, reason: review.blockers.join(';'));
          final prepared = await restore.prepare(preview, review);
          await restore.activate(prepared, review);
          expect((await activeLibrary(localRoot)).path, prepared.directory);
          final result = merged = ReaderStore(
            File('${prepared.directory}/reader.sqlite'),
          );
          final notes = IdeaRepository(result), ai = AiRepository(result);
          copied = (await notes.list()).singleWhere(
            (v) => v.body == 'incoming',
          );
          copiedDraft = DiscussionReplyDraft.decode(
            await notes.draft('reply:${copied.id}'),
          );
          expect(copiedDraft.parentId, isNotNull);
          expect(copiedDraft.unavailable, true);
          expect(
            copiedDraft.identity.parentCreated,
            'missing-original-created',
          );
          expect(await notes.run(copiedDraft.parentId!), isNull);
          final vault = MemoryVault();
          for (final profile in await ai.profiles()) {
            // Explicitly provision only public synthetic keys for this fixture.
            vault.values[profile.credentialStorageId] = 'synthetic-only';
          }
          session = IdeaSession(
            notes,
            ai,
            vault,
            checkSource: (_, _) async {},
            scopeRevision: () => 0,
            available: () => true,
            requestFactory: () => _Offline(sent),
          );
          sessions.add(session);
          await session.discuss(copied);
          later = session.current!;
          expect(
            later.id,
            copiedDraft.parentId,
            reason: 'The missing mapped identity must actually be reused',
          );
          expect(later.ideaId, copied.id);
          usageBefore = (await result.usageTotals()).attempts;
          sent.clear();
        });
        await tester.pumpWidget(
          MaterialApp(
            home: IdeaHistoryPage(
              repository: IdeaRepository(merged!),
              session: session,
              bookId: copied.bookId,
              idea: copied,
            ),
          ),
        );
        final input = find.byKey(const ValueKey('idea-question'));
        final send = find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '发送点子追问',
        );
        await waitForRealUi(
          tester,
          () =>
              input.evaluate().isNotEmpty &&
              tester.widget<TextField>(input).controller!.text ==
                  'old text whose parent was missing',
        );
        await settleDatabase(tester);
        final enabled = tester.widget<IconButton>(send).onPressed != null;
        await tester.tap(send);
        if (enabled) {
          await waitForRealUi(
            tester,
            () => !session.busy,
            reason:
                'Explicit click must finish production preflight or generation',
          );
        }
        await settleDatabase(tester);
        final usageAfter = (await tester.runAsync(() => merged!.usageTotals()))!
            .attempts;
        final observed = {
          'incomingMissingParent': 999,
          'mappedMissingParent': copiedDraft.parentId,
          'laterRunId': later.id,
          'laterRunIdea': later.ideaId,
          'copiedIdea': copied.id,
          'sendEnabled': enabled,
          'dispatches': sent.length,
          'busy': session.busy,
          'status': session.status,
          'error': session.error,
          'actualNewParent': session.current?.id == later.id
              ? null
              : session.current?.parentId,
          'usageBeforeClick': usageBefore,
          'usageAfterClick': usageAfter,
          'originalLocalNote': existing.note.id,
          'incomingNote': source.note.id,
        };
        expect(
          {'dispatches': sent.length, 'usageAfterClick': usageAfter},
          {'dispatches': 0, 'usageAfterClick': usageBefore},
          reason:
              'The old missing branch must stay unavailable after an unrelated new answer occupies its mapped integer ID: ${jsonEncode(observed)}',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        for (final session in sessions) {
          session.dispose();
        }
        if (merged != null) await closeTestStore(tester, merged!);
        await closeTestStore(tester, local);
        await closeTestStore(tester, incoming);
        await tester.runAsync(() async {
          if (!temp.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('bandu-missing-parent-reuse-')) {
            throw StateError('Unexpected synthetic fixture');
          }
          await temp.delete(recursive: true);
        });
      }
    },
  );
}
