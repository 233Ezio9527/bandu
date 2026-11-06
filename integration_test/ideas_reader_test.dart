import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/explanation_view.dart';
import 'package:bandu_reader/ui/idea_label.dart';
import 'package:bandu_reader/ui/idea_library.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'test-only';
  @override
  Future<void> write(String id, String value) async {}
  @override
  Future<void> delete(String id) async {}
}

class _Request extends ChatRequest {
  _Request(this.capture, this.live);
  final void Function(List<Map<String, String>>) capture;
  final bool live;
  final _delegate = ChatRequest();
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    capture(messages);
    if (live) {
      yield* _delegate.stream(profile, key, messages);
    } else {
      yield const ChatEvent(
        text: '## 一种猜测\n\n**银狐**也许负责守桥，这是推测，需要更多已读证据。\n\n- 观察行为\n- 记录疑问',
      );
      yield const ChatEvent(usage: 20, finish: 'stop');
    }
  }

  @override
  void cancel() {
    super.cancel();
    _delegate.cancel();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    '20M native reader: direct composer, discussion, export, full backup and restored reading',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const fixture = String.fromEnvironment('BANDU_LARGE_FIXTURE');
      const credential = String.fromEnvironment('BANDU_AI_CREDENTIAL_FILE');
      final live = credential.isNotEmpty;
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('library-v010-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final ai = AiRepository(store), notes = IdeaRepository(store);
      final vault = SystemKeyVault(Directory('${scratch.path}/secrets'));
      final capture = GlobalKey();
      var requestNumber = 0;
      final sent = <List<Map<String, String>>>[];
      Future<void> stage(String name) async {
        debugPrint('v010 stage: $name');
        await File('${scratch.path}/stage.txt')
            .writeAsString(name, flush: true);
      }

      try {
        final novel = File('${scratch.path}/originals/original-20m.txt');
        await novel.parent.create(recursive: true);
        final sink = novel.openWrite();
        sink.write('林舟来到石桥，银狐抬头看他。他想知道银狐为什么留在这里。\n\n');
        await sink.addStream(File(fixture).openRead());
        await sink.close();
        final book = await store.addBook('2000 万字 · 灵感库验证', novel.path);
        await IngestJob().run(
          novel.path,
          (blocks) => store.addBlocks(book, blocks),
          (_) {},
        );
        await store.setState(book, 'ready');
        final otherFile = File('${scratch.path}/originals/other.txt');
        await otherFile.writeAsString('另一部原创书的正文。');
        final other = await store.addBook('另一部原创书', otherFile.path);
        await notes.add(other, '另一部书的独立点子', ['世界观']);
        await ai.saveProfile(
          ApiProfile(
            id: 'deepseek',
            name: 'DeepSeek',
            baseUrl: 'https://api.deepseek.com',
            model: live ? 'deepseek-v4-flash' : 'local-layout',
            isDefault: true,
            maxTokens: 256,
          ),
        );
        await ai.saveSettings(
          book,
          const CompanionSettings(
            profileId: 'deepseek',
            length: '简短',
            prompt: '只用三句话讨论读者的猜想，不确认作品事实。',
          ),
        );
        if (live) {
          await vault.directory.create(recursive: true);
          await File(credential)
              .copy('${vault.directory.path}/deepseek.secret');
        }
        // Register before the autofocus field is ever created. In a native
        // Profile run, registering after focus misses TextInput.setClient.
        tester.testTextInput.register();
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${scratch.path}/originals'),
              vault: live ? vault : _Vault(),
              requestFactory: () =>
                  _Request(sent.add, live && requestNumber++ == 1),
            ),
          ),
        );
        await _settle(tester);
        await tester.tap(find.text('2000 万字 · 灵感库验证'));
        await _settle(tester);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        await _capture(capture, '${scratch.path}/reader-emoji.png');
        await stage('reader captured; requesting simulated explanation');
        await tester.tap(find.byKey(const ValueKey('explain-visible')));
        await _until(
          tester,
          () async =>
              (await ai.history(book)).firstOrNull?.status == 'complete',
        );
        await _settle(tester);
        final origin = (await ai.history(book)).first;
        await stage('explanation complete; opening composer');
        final ideaButton = find.descendant(
          of: find.byType(ExplanationView),
          matching: find.byType(IdeaLabel),
        );
        await tester.ensureVisible(ideaButton);
        await _settle(tester);
        await tester.tap(ideaButton);
        await _settle(tester);
        expect(find.byType(IdeaComposePage), findsOneWidget);
        await stage('composer visible; entering original thought');
        await tester.enterText(
          find.byKey(const ValueKey('idea-body')),
          '我猜银狐留下来可能是在履行某种约定；也可能只是喜欢石桥。',
        );
        await tester.enterText(
          find.byKey(const ValueKey('idea-tags')),
          '种族，人物，伏笔',
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('idea-body')))
              .controller!
              .text,
          '我猜银狐留下来可能是在履行某种约定；也可能只是喜欢石桥。',
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const ValueKey('idea-tags')))
              .controller!
              .text,
          '种族，人物，伏笔',
        );
        await _settle(tester);
        await _capture(capture, '${scratch.path}/composer-input.png');
        await tester.ensureVisible(find.text('仅保存'));
        await _settle(tester);
        await stage('saving original thought');
        await tester.tap(find.text('仅保存'));
        await _until(
          tester,
          () async => (await notes.list(bookId: book)).isNotEmpty,
        );
        await _settle(tester);
        final original = (await notes.list(bookId: book)).single;
        expect(original.explanationId, origin.id);
        expect(original.excerpt, origin.content);
        expect(
          sent.length,
          1,
        ); // The one simulated explanation; save-only makes no request.
        await _capture(capture, '${scratch.path}/saved-idea.png');
        await stage('saved-only verified; starting discussion');
        await tester.tap(find.text('从原始点子开始讨论'));
        await _until(
          tester,
          () async =>
              (await notes.runs(
                book,
                ideaId: original.id,
              )).firstOrNull?.status ==
              'complete',
        );
        await _settle(tester);
        final discussion = (await notes.runs(book, ideaId: original.id)).single;
        expect(discussion.content, isNotEmpty);
        expect(sent.length, 2);
        expect(jsonEncode(sent.last), contains('主观假设'));
        await _capture(capture, '${scratch.path}/discussion.png');
        await stage('discussion complete; sending followup');
        await tester.enterText(
          find.byKey(const ValueKey('idea-question')),
          '先把这两种猜测分开整理，暂不确认结论。',
        );
        await tester.tap(find.byTooltip('发送点子追问'));
        await _until(
          tester,
          () async =>
              (await notes.runs(book, ideaId: original.id)).length == 2 &&
              (await notes.runs(book, ideaId: original.id)).first.status ==
                  'complete',
        );
        final followup = (await notes.runs(book, ideaId: original.id)).first;
        await stage('followup complete; opening library');
        expect(followup.parentId, discussion.id);
        await tester.pageBack();
        await _settle(tester);
        await tester.tap(find.byKey(const ValueKey('book-ideas')));
        await _settle(tester);
        expect(find.byType(IdeaComposePage), findsOneWidget);
        await tester.tap(find.byTooltip('本书点子库'));
        await _settle(tester);
        expect(find.byType(IdeaLibraryPage), findsOneWidget);
        await _until(
          tester,
          () async => find.byType(Checkbox).evaluate().isNotEmpty,
        );
        await tester.tap(find.byType(Checkbox));
        await _settle(tester);
        await _capture(capture, '${scratch.path}/book-library.png');
        await stage('library selection ready; starting summary');
        await tester.tap(find.text('AI 总结所选 · 保留原始点子'));
        await _until(
          tester,
          () async =>
              (await notes.runs(book)).firstOrNull?.status == 'complete',
        );
        await _settle(tester);
        final summary = (await notes.runs(book)).single;
        expect((await notes.byId(original.id))!.body, original.body);
        expect(
          (jsonDecode(summary.snapshot)['notes'] as List).single['body'],
          original.body,
        );
        await _capture(capture, '${scratch.path}/summary.png');
        await tester.pageBack();
        await _settle(tester);
        await tester.pageBack();
        await _settle(tester);
        await tester.pageBack();
        await _settle(tester);
        await tester.tap(find.byTooltip('跨书灵感总览'));
        await _settle(tester);
        await _until(
          tester,
          () async => find.text('另一部书的独立点子').evaluate().isNotEmpty,
        );
        await _capture(capture, '${scratch.path}/overview.png');
        await tester.pageBack();
        await _settle(tester);
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('存储与备份'));
        await _settle(tester);
        await _capture(capture, '${scratch.path}/storage.png');
        await stage('exporting and restoring full 20M library');
        final backup = LibraryBackup(store, scratch, scratch);
        final archive = await backup.create(
          Directory('${scratch.path}/.maintenance/native'),
        );
        final backupBytes = await archive.length();
        final preview = await backup.inspect(archive);
        expect(preview.books, 2);
        expect(preview.ideas, 2);
        expect((await activeLibrary(scratch)).path, scratch.path);
        await backup.activate(preview);
        final restoredRoot = await activeLibrary(scratch);
        final restored = ReaderStore(
          File('${restoredRoot.path}/reader.sqlite'),
        );
        late int exportedNotes;
        try {
          final copied = IdeaRepository(restored);
          expect((await copied.byId(original.id))!.body, original.body);
          expect((await copied.byId(original.id))!.explanationId, origin.id);
          expect(
            (await copied.runs(book, ideaId: original.id)).first.parentId,
            discussion.id,
          );
          expect((await copied.runs(book)).single.content, summary.content);
          expect(
            (await restored.selection(book, 0, 500)).text,
            (await store.selection(book, 0, 500)).text,
          );
          final md = await exportIdeas(
            restored,
            Directory('${scratch.path}/exports/md'),
          );
          final json = await exportIdeas(
            restored,
            Directory('${scratch.path}/exports/json'),
            json: true,
          );
          final exported = jsonDecode(await json.readAsString());
          exportedNotes = (exported['ideas'] as List).length;
          expect(exportedNotes, 2);
          expect((exported['runs'] as List).length, 3);
          expect(await md.readAsString(), contains(original.body));
          expect(
            sent.length,
            4,
          ); // no extra network calls during export/restore
          await tester.pumpWidget(
            RepaintBoundary(
              key: capture,
              child: BanduApp(
                key: const ValueKey('restored-library'),
                store: restored,
                library: Directory('${restoredRoot.path}/originals'),
                container: scratch,
                vault: _Vault(),
                requestFactory: () => _Request(sent.add, false),
              ),
            ),
          );
          await _settle(tester);
          await tester.tap(find.text('2000 万字 · 灵感库验证'));
          await _settle(tester);
          await _capture(capture, '${scratch.path}/restored-reader.png');
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await Future<void>.delayed(const Duration(milliseconds: 100));
        } finally {
          await restored.close();
        }
        await stage('restored reading and exports verified; writing report');
        expect(tester.takeException(), isNull);
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'units': (await store.books())
                .firstWhere((b) => b.id == book)
                .units,
            'liveApi': live,
            'liveLogicalRequests': live ? 1 : 0,
            'liveUsage': live ? discussion.usage : null,
            'totalRequestsIncludingFakes': sent.length,
            'saveOnlyRequests': 0,
            'originalRetained': true,
            'explanationContextLinked': true,
            'followupParentVerified': true,
            'crossBookOverviewVerified': true,
            'bottomShortcutDirectCompose': true,
            'fullBackupBytes': backupBytes,
            'restoredBooks': preview.books,
            'exportedNotes': exportedNotes,
            'originalLibraryRetained': true,
            'restoredReadingVerified': true,
            'rssMiB': ProcessInfo.currentRss / 1048576,
            'peakRssMiB': ProcessInfo.maxRss / 1048576,
            'mode': 'Windows Profile software rendering',
          }),
        );
      } catch (e) {
        debugPrint('v010 workflow failed: $e');
        if (capture.currentContext != null) {
          await _capture(capture, '${scratch.path}/failure.png');
        }
        rethrow;
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        if (live) await vault.delete('deepseek');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await store.close();
      }
    },
  );
}

Future<void> _until(
  WidgetTester tester,
  Future<bool> Function() condition,
) async {
  for (var i = 0; i < 480; i++) {
    await tester.pump(const Duration(milliseconds: 250));
    if (await condition()) return;
  }
  throw StateError('Native workflow did not complete');
}

Future<void> _capture(GlobalKey key, String path) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(bytes.buffer.asUint8List());
  image.dispose();
}

Future<void> _settle(WidgetTester tester) async {
  // Native text fields can keep scheduling caret frames. Advance a bounded
  // number of real frames rather than waiting for the whole app to be idle.
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
