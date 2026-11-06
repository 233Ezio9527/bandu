import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/ideas/session.dart';
import 'package:bandu_reader/ideas/summary_context.dart';
import 'package:bandu_reader/ideas/summary_export.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest;

void main() {
  late Directory root;
  late ReaderStore store;
  late IdeaRepository notes;
  late IdeaSession session;
  late IdeaRun original, child;
  late SummaryEdit edit;
  late int book;
  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'bandu-summary-thread-export-',
    );
    final file = File('${root.path}/originals/book.txt');
    await file.parent.create(recursive: true);
    await file.writeAsString('银狐守桥。');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    notes = IdeaRepository(store);
    final ai = AiRepository(store);
    book = await store.addBook('合成银狐', file.path);
    await store.addBlocks(book, [const TextBlock(0, 0, '银狐守桥。')]);
    await ai.saveProfile(
      const ApiProfile(
        id: 'one',
        name: '合成',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      ),
    );
    session = IdeaSession(
      notes,
      ai,
      MemoryVault()..values['one'] = 'synthetic-only',
      checkSource: (_, _) async {},
      scopeRevision: () => 0,
      available: () => true,
      requestFactory: () => ImmediateRequest((_) {}),
    );
    final note = await notes.add(book, '这是原始点子', ['假设']);
    await session.summarize(book, [note.id]);
    original = session.current!;
    edit = await store.saveSummaryEdit(original.id, '这是作为输入的读者整理稿');
    await session.followSummary(original, '请检查整理稿', editId: edit.id);
    child = session.current!;
    await notes.saveDraft(
      'summary:$book',
      SummaryReplyDraft('未发送的草稿', parentId: child.id).encode(),
    );
  });
  tearDown(() async {
    session.dispose();
    await store.close();
    await root.delete(recursive: true);
  });
  test('Markdown, JSON and complete backup retain branch, manual input snapshot and draft selection', () async {
    final md = await exportIdeas(
      store,
      Directory('${root.path}/md'),
      json: false,
    );
    final text = await md.readAsString();
    expect(text, contains('本次采用的读者整理稿 #${edit.id}'));
    expect(text, contains('这是作为输入的读者整理稿'));
    expect(text, contains('前文版本：${original.id}'));
    final json = await exportIdeas(
      store,
      Directory('${root.path}/json'),
      json: true,
    );
    final rows = (jsonDecode(await json.readAsString()) as Map)['runs'] as List;
    final preserved = rows.where((r) => r['id'] == child.id).single;
    expect(jsonDecode(preserved['snapshot'])['summaryEdit']['body'], edit.body);
    final service = LibraryBackup(store, root, root);
    final archive = await service.create(Directory('${root.path}/backup'));
    final preview = await service.inspect(archive);
    final copy = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      final restored = (await IdeaRepository(copy).run(child.id))!;
      expect(restored.snapshot, child.snapshot);
      expect(restored.parentId, original.id);
      expect((await copy.summaryEdit(edit.id))!.body, edit.body);
      final draft = SummaryReplyDraft.decode(
        await IdeaRepository(copy).draft('summary:$book'),
      );
      expect(draft.parentId, child.id);
      expect(draft.text, '未发送的草稿');
      expect((await activeLibrary(root)).path, root.path);
    } finally {
      await copy.close();
      preview.discardCredentials();
    }
  });
  test('branch PDF includes the selected inputs and refuses a missing context record without changing the source', () async {
    final font = await File('assets/fonts/BanduReportSC-Regular.ttf')
        .readAsBytes();
    final pdf = await exportSummaryPdf(
      store,
      Directory('${root.path}/pdf'),
      child.id,
      font,
    );
    expect(ascii.decode(await pdf.openRead(0, 5).first), '%PDF-');
    expect(await pdf.length(), greaterThan(10000));
    final snapshot = jsonDecode(child.snapshot) as Map;
    snapshot['context'] = [999999];
    await store.customStatement('UPDATE idea_runs SET snapshot=? WHERE id=?', [
      jsonEncode(snapshot),
      child.id,
    ]);
    await expectLater(
      exportSummaryPdf(
        store,
        Directory('${root.path}/missing'),
        child.id,
        font,
      ),
      throwsStateError,
    );
    expect((await notes.run(original.id))!.content, original.content);
    expect((await store.summaryEdit(edit.id))!.body, edit.body);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
