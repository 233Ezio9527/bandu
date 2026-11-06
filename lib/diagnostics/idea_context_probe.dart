// Synthetic Release workload; excluded from the normal application entry.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../ai/chat_client.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import '../ideas/attachment.dart';
import '../ideas/attachment_access.dart';
import '../ideas/repository.dart';
import '../ideas/session.dart';
import '../ideas/summary_context.dart';
import '../ui/epub_surface.dart';
import '../ui/continuous_reader.dart';
import '../ui/idea_editor.dart';
import '../ui/idea_library.dart';
import 'disposal_wait.dart';

class _Vault implements KeyVault {
  @override
  Future<String?> read(String id) async => 'synthetic-context-055';
  @override
  Future<void> write(String id, String value) async =>
      throw StateError('Not used');
  @override
  Future<void> delete(String id) async => throw StateError('Not used');
}

class _Response extends ChatRequest {
  _Response(this.capture);
  final Future<void> Function(List<Map<String, String>>) capture;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) async* {
    await capture(messages);
    yield const ChatEvent(text: '### 合成跨书归纳\n');
    for (var part = 0; part < 12; part++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      yield ChatEvent(text: '点子 $part：仅为读者的合成假设，不能凭另一作品确认。\n' * 3);
    }
    yield const ChatEvent(usage: 20, finish: 'stop');
  }
}

Future<void> runIdeaContextProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final books = await store.books();
  if (books.length != 1 ||
      books.single.id != 1 ||
      books.single.units != 20000000) {
    throw StateError('One trusted synthetic 20M-unit book required');
  }
  final sourceFile = File(books.single.path);
  final hash = (await sha256.bind(sourceFile.openRead()).first).toString();
  final open = await wait(
    (w) => w is InkWell && w.key == const ValueKey('shelf-open-1'),
  );
  await sample('contexts-shelf-start');
  (open.widget as InkWell).onTap!();
  final reader = await wait((w) => w is EpubSurface);
  final viewportReader = await wait(
    (w) => w is ContinuousReader && w.bookId == 1,
  );
  await sample('contexts-large-reader-open');
  List<SourceRange> liveVisible() {
    final clips = <Element>[], surfaces = <Element>[];
    void visit(Element element) {
      final widget = element.widget;
      if (widget is ClipRect && widget.clipper != null) clips.add(element);
      if (widget is EpubSurface) surfaces.add(element);
      element.visitChildElements(visit);
    }

    visit(viewportReader);
    final clip = clips.first;
    final box = clip.findRenderObject() as RenderBox;
    final rect = (clip.widget as ClipRect).clipper!
        .getClip(box.size)
        .shift(box.localToGlobal(Offset.zero));
    final occlusions =
        (viewportReader.widget as ContinuousReader).occlusions?.call() ??
        const <Rect>[];
    final ranges = <SourceRange>[
      for (final element in surfaces)
        ...((element as StatefulElement).state as EpubSurfaceState)
            .visibleRanges(rect, occlusions: occlusions),
    ]..sort((a, b) => a.start.compareTo(b.start));
    if (ranges.isEmpty) {
      throw StateError('Synthetic reader has no visible text');
    }
    return ranges;
  }

  Future<void> liveCheck(
    SourceSelection source,
    CompanionSettings settings,
  ) async {
    if (source.bookId != 1) throw StateError('This source book is closed');
    final visible = liveVisible();
    if (!await store.permitsSource(
      1,
      SourceRange(source.start, source.end),
      visible: visible,
      position: visible.first.start,
      historical: settings.historicalRead,
    )) {
      final denied = File('${root.path}/context-scope-denial.json');
      if (!await denied.exists()) {
        await denied.writeAsString(
          jsonEncode({
            'book': source.bookId,
            'start': source.start,
            'end': source.end,
            'savedPosition': (await store.readingState(source.bookId)).offset,
            'visible': [
              for (final range in visible) [range.start, range.end],
            ],
          }),
        );
      }
      throw StateError('Source is outside the real reader viewport');
    }
  }

  final painted = liveVisible();
  final liveReferences = <SourceSelection>[];
  for (final range in painted) {
    final source = await store.selection(1, range.start, range.end);
    var cursor = range.start, chunk = 0;
    for (final grapheme in source.text.characters) {
      if (chunk + grapheme.length > 60 && chunk > 0) {
        liveReferences.add(await store.selection(1, cursor, cursor + chunk));
        cursor += chunk;
        chunk = 0;
        if (liveReferences.length == 4) break;
      }
      chunk += grapheme.length;
    }
    if (liveReferences.length == 4) break;
    if (chunk > 0) {
      liveReferences.add(await store.selection(1, cursor, cursor + chunk));
    }
    if (liveReferences.length == 4) break;
  }
  if (liveReferences.length != 4) {
    throw StateError('Four visible synthetic excerpts required');
  }
  await File('${root.path}/context-visible-fixture.json').writeAsString(
    jsonEncode({
      'book': 1,
      'visible': [
        for (final range in painted) [range.start, range.end],
      ],
      'references': [
        for (final source in liveReferences) [source.start, source.end],
      ],
    }),
  );

  final otherFile = File('${root.path}/originals/context-second.txt');
  final otherText = '合成的桥灯线索。' * 200;
  await otherFile.writeAsString(otherText);
  final second = await store.addBook('合成第二本书', otherFile.path);
  await store.addBlocks(second, [TextBlock(0, 0, otherText)]);
  await store.setState(second, 'ready');
  final notes = IdeaRepository(store), ai = AiRepository(store);
  const profile = ApiProfile(
    id: 'contexts055',
    name: '合成离线模型',
    baseUrl: 'https://example.invalid',
    model: 'local-synthetic',
    isDefault: true,
  );
  await ai.saveProfile(profile);
  final origins = <int, AiExplanation>{};
  for (final id in [1, second]) {
    await store.markRead(id, [const SourceRange(0, 1000)]);
    await store.saveReadingState(id, const ReadingState(offset: 1000));
    await ai.saveSettings(
      id,
      const CompanionSettings(profileId: 'contexts055'),
    );
    final origin = await ai.create(
      id == 1 ? liveReferences.first : await store.selection(id, 0, 60),
      profile,
      const CompanionSettings(profileId: 'contexts055'),
    );
    origins[id] = origin.update(
      content: '**可能**是合成线索，仍待原文核验。',
      status: 'complete',
    );
    await ai.save(origins[id]!);
  }
  final ids = <int>[];
  var initialContexts = 0;
  for (var index = 0; index < 20; index++) {
    final book = index.isEven ? 1 : second;
    final stamp = (await store.filterPolicy(book)).version;
    final contexts = <IdeaAttachment>[];
    for (var part = 0; part < 4; part++) {
      contexts.add(
        IdeaAttachment.original(
          book == 1
              ? liveReferences[part]
              : await store.selection(book, part * 60, (part + 1) * 60),
          filterVersion: stamp,
        ),
      );
      contexts.add(
        IdeaAttachment.ai(
          origins[book]!,
          '${origins[book]!.content} 合成项 $part',
          filterVersion: stamp,
        ),
      );
    }
    final note = await notes.add(
      book,
      '这是读者的合成猜想，不能当作原著事实。' * 8,
      ['合成'],
      title: '合成点子 $index',
      attachments: contexts,
    );
    ids.add(note.id);
    initialContexts += contexts.length;
  }
  await sample('contexts-20-notes-160-attachments');
  var requests = 0;
  final dispatchBookmarks = <Map<String, int>>[];
  final dispatchVisible = <List<List<int>>>[];
  final session = IdeaSession(
    notes,
    ai,
    _Vault(),
    checkSource: liveCheck,
    scopeRevision: () => 0,
    available: () => true,
    requestFactory: () => _Response((messages) async {
      requests++;
      final raw = jsonDecode(messages[1]['content']!)['原始点子'] as List;
      if (raw.length != 20 || !messages.first['content']!.contains('严格防剧透')) {
        throw StateError('Incomplete or relaxed synthetic context');
      }
      dispatchBookmarks.add({
        for (final id in [1, second])
          '$id': (await store.readingState(id)).offset,
      });
      dispatchVisible.add([
        for (final range in liveVisible()) [range.start, range.end],
      ]);
    }),
  );
  final access = IdeaAttachmentAccess(ai, checkSource: liveCheck);
  final runs = <int>[];
  final counts = <int>[];
  Future<void> closed(Future<void> route, Type type) async {
    Navigator.of(reader).pop();
    await route;
    await waitForDiagnosticDisposal(
      root: Navigator.of(reader).context as Element,
      matches: (w) => w.runtimeType == type,
      frames: frames,
    );
  }

  Future<Element> lazyAction(
    Element page,
    bool Function(Widget) predicate,
  ) async {
    Element? result;
    ScrollableState? scroll;
    void visit(Element element) {
      if (predicate(element.widget)) result ??= element;
      if (element is StatefulElement && element.state is ScrollableState) {
        scroll ??= element.state as ScrollableState;
      }
      element.visitChildElements(visit);
    }

    for (var attempt = 0; attempt < 40; attempt++) {
      visit(page);
      if (result != null) return result!;
      if (scroll == null) throw StateError('Missing diagnostic scroll');
      final position = scroll!.position;
      position.jumpTo(
        (position.pixels + position.viewportDimension * .65).clamp(
          0,
          position.maxScrollExtent,
        ),
      );
      await frames(const Duration(milliseconds: 120));
    }
    throw StateError('Lazy diagnostic action not found');
  }

  try {
    for (var cycle = 0; cycle < 4; cycle++) {
      final current = (await notes.byId(ids.first))!;
      final composeRoute = Navigator.of(reader).push<void>(
        MaterialPageRoute(
          builder: (_) => IdeaComposePage(
            repository: notes,
            bookId: 1,
            bookTitle: '两千万字符合成书',
            contextAccess: access,
            initialAttachments: current.attachments,
          ),
        ),
      );
      final compose = await wait((w) => w is IdeaComposePage);
      final body = await wait(
        (w) =>
            w is TextField &&
            w.key == const ValueKey('idea-body') &&
            w.enabled != false,
      );
      final field = body.widget as TextField;
      field.controller!.text = '合成草稿 $cycle';
      field.onChanged!(field.controller!.text);
      final remove = await lazyAction(
        compose,
        (w) => w is IconButton && w.tooltip == '移除这项上下文',
      );
      (remove.widget as IconButton).onPressed!();
      await frames(const Duration(milliseconds: 700));
      await sample('contexts-compose-edited-$cycle');
      await closed(composeRoute, IdeaComposePage);
      await frames(const Duration(milliseconds: 200));
      final draft = jsonDecode(await notes.draft('new:1:0'));
      if ((draft['context']['attachments'] as List).length !=
          current.attachments.length - 1) {
        throw StateError('Disposed composer lost context changes');
      }
      await sample('contexts-draft-closed-$cycle');
      await notes.saveDraft('new:1:0', '');
      final editRoute = Navigator.of(reader).push<void>(
        MaterialPageRoute(
          builder: (_) => IdeaEditorPage(
            repository: notes,
            idea: current,
            contextAccess: access,
          ),
        ),
      );
      final editor = await wait((w) => w is IdeaEditorPage);
      final editRemove = await lazyAction(
        editor,
        (w) => w is IconButton && w.tooltip == '移除这项上下文',
      );
      (editRemove.widget as IconButton).onPressed!();
      await frames(const Duration(milliseconds: 200));
      await sample('contexts-editor-open-$cycle');
      final save = await lazyAction(
        editor,
        (w) =>
            w is FilledButton &&
            w.child is Text &&
            (w.child as Text).data == '保存修改',
      );
      (save.widget as FilledButton).onPressed!();
      await editRoute;
      await waitForDiagnosticDisposal(
        root: Navigator.of(reader).context as Element,
        matches: (w) => w is IdeaEditorPage,
        frames: frames,
      );
      final count = (await notes.byId(current.id))!.attachments.length;
      if (count != current.attachments.length - 1 ||
          (await notes.revisions(current.id)).length != cycle + 1) {
        throw StateError('Editor context history changed');
      }
      counts.add(count);
      await sample('contexts-editor-saved-$cycle');
      Object? generationError;
      final generated = session.summarizeAcrossBooks(1, ids).catchError((
        Object error,
      ) {
        generationError = error;
      });
      final streamingDeadline = DateTime.now().add(const Duration(seconds: 30));
      while (session.content.isEmpty && session.busy) {
        if (DateTime.now().isAfter(streamingDeadline)) {
          throw StateError('Synthetic stream did not produce content');
        }
        await frames(const Duration(milliseconds: 50));
      }
      if (generationError != null || !session.busy && session.content.isEmpty) {
        throw StateError(
          'Synthetic summary rejected before sampling: ${generationError ?? session.error}',
        );
      }
      await sample('contexts-summary-streaming-$cycle');
      if (!session.busy || session.content.isEmpty) {
        throw StateError(
          'Streaming sample did not capture an active partial answer',
        );
      }
      await generated;
      final summary = session.current!;
      if (summary.status != 'complete' ||
          summarySnapshotNotes(summary).length != 20) {
        throw StateError('Cross-book synthetic summary failed');
      }
      runs.add(summary.id);
      final historyRoute = Navigator.of(reader).push<void>(
        MaterialPageRoute(
          builder: (_) =>
              IdeaHistoryPage(repository: notes, session: session, bookId: 1),
        ),
      );
      await wait((w) => w is IdeaHistoryPage);
      await frames(const Duration(milliseconds: 400));
      await sample('contexts-summary-history-$cycle');
      await session.followSummary(summary, '继续讨论这版合成总结 $cycle');
      if (session.current!.status != 'complete') {
        throw StateError('Synthetic follow-up failed');
      }
      runs.add(session.current!.id);
      await sample('contexts-follow-up-ready-$cycle');
      await closed(historyRoute, IdeaHistoryPage);
      await sample('contexts-history-closed-$cycle');
    }
    final after = (await sha256.bind(sourceFile.openRead()).first).toString();
    if (after != hash ||
        requests != 8 ||
        (await store.usageTotals()).attempts != 8) {
      throw StateError('Canonical source or synthetic request count changed');
    }
    final back = await wait(
      (w) => w is IconButton && w.tooltip == '返回书架' && w.onPressed != null,
    );
    (back.widget as IconButton).onPressed!();
    await wait((w) => w is InkWell && w.key == const ValueKey('shelf-open-1'));
    await sample('contexts-shelf-idle');
    await File('${root.path}/idea-context-probe.json').writeAsString(
      jsonEncode({
        'verified': true,
        'sourceUnits': 20000000,
        'sourceBytes': await sourceFile.length(),
        'sourceSha256': after,
        'originalsPreserved': true,
        'books': [1, second],
        'notes': ids,
        'initialAttachmentCount': initialContexts,
        'editedAttachmentCounts': counts,
        'runs': runs,
        'cycles': 4,
        'syntheticStreamRequests': requests,
        'realApiRequests': 0,
        'usageOwner': 1,
        'dispatchBookmarks': dispatchBookmarks,
        'liveBookId': 1,
        'dispatchVisibleRanges': dispatchVisible,
        'draftContextPreserved': true,
        'callbackActionsNotPhysicalGestures': true,
      }),
    );
  } finally {
    session.dispose();
  }
}
