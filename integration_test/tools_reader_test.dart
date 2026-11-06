import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/text_search.dart';
import 'package:bandu_reader/ui/text_search_page.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/ui/cover_image.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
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
    'auto companion, movable workspace, 1000-book shelf and 20M reader: metadata, typography, templates, recycle, AI and complete restore',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const fixture = String.fromEnvironment('BANDU_LARGE_FIXTURE');
      const credential = String.fromEnvironment('BANDU_AI_CREDENTIAL_FILE');
      final live = credential.isNotEmpty;
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('tools-v013-');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final ai = AiRepository(store), notes = IdeaRepository(store);
      final vault = SystemKeyVault(Directory('${scratch.path}/secrets'));
      final capture = GlobalKey();
      var displayTitle = '2000 万字 · 阅读模块验证';
      final shelf = ShelfRepository(store, scratch);
      var requestNumber = 0;
      final sent = <List<Map<String, String>>>[];
      Future<void> stage(String name) async {
        debugPrint('v013 stage: $name');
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
        final book = await store.addBook('2000 万字 · 阅读模块验证', novel.path);
        await IngestJob().run(
          novel.path,
          (blocks) => store.addBlocks(book, blocks),
          (_) {},
        );
        await store.setState(book, 'ready');
        final otherFile = File('${scratch.path}/originals/other.txt');
        await otherFile.writeAsString('序言\n卷一 石桥\n银狐走近石桥。\n卷二 林间\n旅人读信。\n');
        final other = await store.addBook('另一部原创书', otherFile.path);
        await IngestJob().run(
          otherFile.path,
          (blocks) => store.addBlocks(other, blocks),
          (_) {},
        );
        await store.setState(other, 'ready');
        await notes.add(other, '另一部书的独立点子', ['世界观']);
        await stage('creating 1000-book synthetic shelf');
        await store.transaction(() async {
          for (var n = 3; n <= 1000; n++) {
            final sample = File('${scratch.path}/originals/sample-$n.txt');
            await sample.writeAsString('原创藏书样本 $n。');
            final id = await store.addBook('原型藏书 $n', sample.path);
            await store.setState(id, 'ready');
          }
        });
        await shelf.move(book, 1000);
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawColor(const ui.Color(0xffe0c89c), ui.BlendMode.src);
        final title = TextPainter(
          text: const TextSpan(
            text: '银狐手记',
            style: TextStyle(
              fontSize: 48,
              color: ui.Color(0xff244936),
              fontFamily: 'Microsoft YaHei',
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: 360);
        title.paint(canvas, const Offset(30, 120));
        final picture = recorder.endRecording();
        final cover = await picture.toImage(400, 600);
        final coverBytes = (await cover.toByteData(
          format: ui.ImageByteFormat.png,
        ))!.buffer.asUint8List();
        await saveBookCover(shelf, book, coverBytes);
        cover.dispose();
        picture.dispose();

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
        await _capture(capture, '${scratch.path}/shelf-1000.png');
        await stage('chapter rules and strict local text search');
        await tester.enterText(
          find.byKey(const ValueKey('shelf-search')),
          '另一部原创书',
        );
        await tester.tap(find.byTooltip('查找书籍'));
        await _settle(tester);
        await tester.tap(find.byKey(ValueKey('shelf-open-$other')));
        await _until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await Future<void>.delayed(const Duration(seconds: 3));
        await tester.pump();
        await _until(
          tester,
          () async => (await store.readStatistics(other)).units > 0,
        );
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('本书章节规则'));
        await _settle(tester);
        await _revealNative(
          tester,
          find.byKey(const ValueKey('chapter-examples')),
        );
        await tester.enterText(
          find.byKey(const ValueKey('chapter-examples')),
          '卷一 石桥\n卷二 林间',
        );
        await _revealNative(tester, find.text('根据示例构建正则'));
        await tester.tap(find.text('根据示例构建正则'));
        await _settle(tester);
        await _revealNative(tester, find.text('预览章节'));
        await tester.tap(find.text('预览章节'));
        await _until(
          tester,
          () async => find.text('应用本次预览').evaluate().isNotEmpty,
        );
        await _capture(capture, '${scratch.path}/chapter-preview.png');
        await _revealNative(tester, find.text('应用本次预览'));
        await tester.tap(find.text('应用本次预览'));
        await _settle(tester);
        await tester.tap(find.text('确认应用'));
        await _until(
          tester,
          () async => (await store.chapters(other)).length == 3,
        );
        await _settle(tester);
        expect((await store.selection(other, 0, 28)).text, startsWith('序言'));
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('本书文本查找'));
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('book-search-query')),
          '银狐',
        );
        await tester.tap(find.text('查找'));
        await _until(
          tester,
          () async => find.text('当前允许范围内没有找到匹配。').evaluate().isNotEmpty,
        );
        await _capture(capture, '${scratch.path}/strict-search.png');
        await tester.pageBack();
        await _settle(tester);
        await tester.tap(find.byTooltip('本书伴读设置'));
        await _settle(tester);
        await _revealNative(
          tester,
          find.widgetWithText(SwitchListTile, '允许使用历史实际已读范围'),
        );
        await tester.tap(find.widgetWithText(SwitchListTile, '允许使用历史实际已读范围'));
        await _revealNative(tester, find.text('保存本书设置'));
        await tester.tap(find.text('保存本书设置'));
        await _settle(tester);
        await tester.tap(find.byTooltip('更多'));
        await _settle(tester);
        await tester.tap(find.text('本书文本查找'));
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('book-search-query')),
          '银狐',
        );
        await tester.tap(find.text('查找'));
        await _until(
          tester,
          () async => find.textContaining('原文位置 [').evaluate().isNotEmpty,
        );
        await _capture(capture, '${scratch.path}/historical-search.png');
        await tester.tap(
          find
              .descendant(
                of: find.byType(TextSearchView),
                matching: find.byType(ListTile),
              )
              .first,
        );
        await _settle(tester);
        await tester.tap(find.byTooltip('返回书架'));
        await _settle(tester);
        final largeSearch = await store.searchText(
          TextSearchAccess(bookId: book, position: 0, strict: false),
          '清晨',
        );
        expect(largeSearch.hits.length, 20);
        expect(largeSearch.nextOffset, isNotNull);
        final nextSearch = await store.searchText(
          TextSearchAccess(bookId: book, position: 0, strict: false),
          '清晨',
          after: largeSearch.nextOffset!,
        );
        expect(
          nextSearch.hits.first.start,
          greaterThan(largeSearch.hits.last.start),
        );
        await stage('local tools verified; continuing full library workflow');

        await tester.tap(find.byTooltip('管理《2000 万字 · 阅读模块验证》'));
        await _settle(tester);
        await tester.tap(find.text('书名 / 分组 / 标签'));
        await _settle(tester);
        displayTitle = '2000 万字 · 银狐手记';
        await tester.enterText(
          find.byKey(const ValueKey('book-title')),
          displayTitle,
        );
        await tester.enterText(
          find.byKey(const ValueKey('book-group')),
          '原创样本',
        );
        await tester.enterText(
          find.byKey(const ValueKey('book-tags')),
          '种族，观察',
        );
        await _revealNative(tester, find.text('保存书籍信息'));
        await tester.tap(find.text('保存书籍信息'));
        await _settle(tester);
        expect((await shelf.byId(book))!.tags, ['种族', '观察']);
        await tester.tap(find.text(displayTitle));
        await _settle(tester);
        await _until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await tester.tap(find.byTooltip('阅读排版'));
        await _settle(tester);
        final slider = tester.getRect(find.byType(Slider).first);
        await tester.tapAt(
          Offset(slider.left + slider.width * .72, slider.center.dy),
        );
        await _settle(tester);
        await _capture(capture, '${scratch.path}/typography.png');
        await _revealNative(tester, find.text('保存本书排版'));
        await tester.tap(find.text('保存本书排版'));
        await _settle(tester);
        expect((await shelf.reading(book)).lineHeight, greaterThan(1.8));
        await tester.tap(find.byTooltip('本书伴读设置'));
        await _settle(tester);
        final prompt = find.byType(TextField);
        await _revealNative(tester, prompt);
        await tester.enterText(prompt, '重点讨论动物种族，引用已读内容，区分推测。');
        await _revealNative(tester, find.text('模板 / 复制到其他书'));
        await tester.tap(find.text('模板 / 复制到其他书'));
        await _settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('template-name')),
          '种族观察',
        );
        await _revealNative(tester, find.text('将当前偏好保存为模板'));
        await tester.tap(find.text('将当前偏好保存为模板'));
        await _settle(tester);
        await _revealNative(
          tester,
          find.byKey(const ValueKey('template-target-search')),
        );
        await tester.enterText(
          find.byKey(const ValueKey('template-target-search')),
          '另一部原创书',
        );
        await tester.tap(find.byTooltip('查找目标书'));
        await _settle(tester);
        await _revealNative(tester, find.byType(CheckboxListTile));
        await tester.tap(find.byType(CheckboxListTile));
        await _settle(tester);
        await _revealNative(tester, find.text('复制当前偏好到所选 1 本书'));
        await tester.tap(find.text('复制当前偏好到所选 1 本书'));
        await _settle(tester);
        await tester.tap(find.text('确认复制'));
        await _settle(tester);
        expect((await ai.settings(other)).strict, true);
        expect((await ai.settings(other)).prompt, '重点讨论动物种族，引用已读内容，区分推测。');
        await _capture(capture, '${scratch.path}/templates.png');
        await _revealNative(
          tester,
          find.widgetWithText(ListTile, '种族观察'),
          delta: -250,
        );
        await tester.tap(find.widgetWithText(ListTile, '种族观察'));
        await _settle(tester);
        await _revealNative(tester, find.text('保存本书设置'));
        await tester.tap(find.text('保存本书设置'));
        await _settle(tester);
        // The copy-success snackbar covers the bottom companion toolbar.
        ScaffoldMessenger.of(
          tester.element(find.byKey(const ValueKey('explain-visible'))),
        ).removeCurrentSnackBar();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        await _capture(capture, '${scratch.path}/reader-emoji.png');
        await stage(
          'configuring left panel, floating toolbar and automatic dwell',
        );
        await tester.tap(find.byTooltip('面板与自动伴读'));
        await _settle(tester);
        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await _settle(tester);
        await tester.tap(find.text('左侧').last);
        await _settle(tester);
        await _revealNative(tester, find.byType(SwitchListTile));
        await tester.tap(find.byType(SwitchListTile));
        await _settle(tester);
        await _revealNative(tester, find.byKey(const ValueKey('auto-delay')));
        await tester.enterText(find.byKey(const ValueKey('auto-delay')), '5');
        await _revealNative(tester, find.text('保存本书交互设置'));
        await tester.tap(find.text('保存本书交互设置'));
        await _settle(tester);
        await tester.drag(
          find.byKey(const ValueKey('toolbar-drag-handle')),
          const Offset(-180, -90),
        );
        await _settle(tester);
        expect((await shelf.experience(book)).panelSide, 'left');
        expect((await shelf.experience(book)).toolbarY, lessThan(1));
        await _capture(capture, '${scratch.path}/movable-workspace.png');
        await stage('waiting for first automatic explanation');
        await _until(
          tester,
          () async =>
              (await ai.history(book)).firstOrNull?.status == 'complete',
        );
        await _settle(tester);
        await tester.tap(find.byTooltip('暂停自动伴读'));
        await _settle(tester);
        expect(sent.length, 1);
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
        await tester.tap(find.byTooltip('返回书架'));
        await _settle(tester);
        for (var round = 0; round < 2; round++) {
          await tester.tap(find.byTooltip('管理《原型藏书 1000》'));
          await _settle(tester);
          await tester.tap(find.text('移入回收站'));
          await _settle(tester);
          await tester.tap(find.widgetWithText(FilledButton, '移入回收站'));
          await _settle(tester);
          await tester.tap(find.byTooltip('更多'));
          await _settle(tester);
          await tester.tap(find.text('回收站'));
          await _settle(tester);
          await _capture(capture, '${scratch.path}/recycle-$round.png');
          await tester.tap(find.byTooltip('管理《原型藏书 1000》'));
          await _settle(tester);
          await tester.tap(find.text(round == 0 ? '恢复到书架' : '永久删除'));
          await _settle(tester);
          if (round == 1) {
            await tester.tap(find.widgetWithText(FilledButton, '永久删除'));
            await _settle(tester);
          }
          await tester.pageBack();
          await _settle(tester);
        }
        expect(await shelf.byId(1000), null);
        expect(
          await File('${scratch.path}/originals/sample-1000.txt').exists(),
          false,
        );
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
        expect(preview.books, 999);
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
          final restoredShelf = ShelfRepository(restored, restoredRoot);
          final restoredBook = (await restoredShelf.byId(book))!;
          expect(restoredBook.group, '原创样本');
          expect(restoredBook.tags, ['种族', '观察']);
          expect(
            await File('${restoredRoot.path}/covers/${restoredBook.cover}')
                .exists(),
            true,
          );
          expect(
            (await restoredShelf.reading(book)).lineHeight,
            greaterThan(1.8),
          );
          expect(
            (await CompanionTemplateRepository(
              AiRepository(restored),
            ).list()).keys,
            ['种族观察'],
          );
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
          await tester.tap(find.text(displayTitle));
          await _settle(tester);
          expect(find.byTooltip('继续自动伴读'), findsOneWidget);
          await Future<void>.delayed(const Duration(seconds: 6));
          await _settle(tester);
          expect(sent.length, 4);
          expect((await restoredShelf.chapterPreferences(other)).examples, [
            '卷一 石桥',
            '卷二 林间',
          ]);
          expect((await restored.chapters(other)).length, 3);
          expect((await restoredShelf.experience(book)).panelSide, 'left');
          expect((await restoredShelf.experience(book)).autoEnabled, true);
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
            'manualChapterRulesVerified': true,
            'strictSearchBoundaryVerified': true,
            'historicalSearchOptInVerified': true,
            'largeFileSearchPagingVerified': true,
            'automaticDwellVerified': true,
            'restoredAutoRemainsPaused': true,
            'leftPanelAndFloatingToolbarRestored': true,
            'units': (await shelf.byId(book))!.book.units,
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
            'initialShelfBooks': 1000,
            'finalShelfBooks': 999,
            'coverRestored': true,
            'groupAndTagsRestored': true,
            'readingOptions': (await shelf.reading(book)).toJson(),
            'templateSavedCopiedAndRestored': true,
            'recycleRestoreAndManualPurge': true,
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
        debugPrint('v013 workflow failed: $e');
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

Future<void> _revealNative(
  WidgetTester tester,
  Finder finder, {
  double delta = 220,
}) async {
  await _settle(tester);
  if (finder.evaluate().isEmpty) {
    final list = find.byType(ListView).first;
    await tester.scrollUntilVisible(
      finder,
      delta,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
  }
  await tester.ensureVisible(finder);
  await _settle(tester);
}
