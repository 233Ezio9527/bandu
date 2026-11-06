import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/library_files.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/corrupt_backup.dart';

void main() {
  late Directory root;
  late ReaderStore store;
  late LibraryBackup service;
  late int book;
  const text = '银狐守着石桥。林舟还没有过桥。';
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-backup-');
    final original = File(p.join(root.path, 'originals', '100.txt'));
    await original.parent.create(recursive: true);
    await original.writeAsString(text);
    store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    book = await store.addBook('原创备份测试', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
    service = LibraryBackup(store, root, root);
  });
  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });
  Directory work(String name) =>
      Directory(p.join(root.path, '.maintenance', name));

  test('schema21+ backup missing navigation structure is rejected before activation', () async {
    final archive = await corruptBackupDatabase(
      await service.create(work('valid-navigation')),
      work('missing-navigation'),
      (database) => database.execute('DROP TABLE epub_navigation_state'),
    );
    await expectLater(
      service.inspect(archive),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('导航数据结构'),
        ),
      ),
    );
    expect((await activeLibrary(root)).path, root.path);
    expect((await store.selection(book, 0, text.length)).text, text);
  });

  test('schema24 backup missing fonts is rejected before activation', () async {
    final archive = await corruptBackupDatabase(
      await service.create(work('valid-fonts')),
      work('missing-fonts'),
      (database) => database.execute('DROP TABLE local_fonts'),
    );
    await expectLater(
      service.inspect(archive),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('本地字体结构'),
        ),
      ),
    );
    expect((await activeLibrary(root)).path, root.path);
    expect((await store.selection(book, 0, text.length)).text, text);
  });

  test('backup rejects malformed font identity before activation', () async {
    final archive = await corruptBackupDatabase(
      await service.create(work('valid-font')),
      work('invalid-font'),
      (database) => database.execute('INSERT INTO local_fonts VALUES(?,?,?)', [
        '',
        '坏字体',
        Uint8List(12),
      ]),
    );
    await expectLater(
      service.inspect(archive),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('字体库超出支持范围'),
        ),
      ),
    );
    expect((await activeLibrary(root)).path, root.path);
  });

  test(
    'schema22 backup missing Markdown assets is rejected before activation',
    () async {
      final archive = await corruptBackupDatabase(
        await service.create(work('valid-markdown')),
        work('missing-markdown'),
        (database) => database.execute('DROP TABLE markdown_assets'),
      );
      await expectLater(
        service.inspect(archive),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('Markdown 排版或图片结构'),
          ),
        ),
      );
      expect((await activeLibrary(root)).path, root.path);
      expect((await store.selection(book, 0, text.length)).text, text);
    },
  );

  test('WAL snapshot restores originals, references, branches, drafts and per-book preferences without credentials', () async {
    const profile = ApiProfile(
      id: 'one',
      name: '测试',
      baseUrl: 'https://example.com',
      model: 'local',
      isDefault: true,
      pricing: ApiPricing(
        model: 'local',
        currency: 'CNY',
        inputMicroPerMillion: 2500000,
        outputMicroPerMillion: 5000000,
      ),
    );
    final ai = AiRepository(store), notes = IdeaRepository(store);
    await ai.saveProfile(profile);
    await ai.saveSettings(
      book,
      const CompanionSettings(
        profileId: 'one',
        prompt: '只关注种族',
        taskPrompts: {AiTask.analysis: '整理动物设定'},
      ),
    );
    await store.saveReadingState(
      book,
      const ReadingState(offset: 8, fontSize: 24),
    );
    final selected = await store.selection(book, 0, 7);
    await store.saveQuote(selected);
    await store.markRead(book, [const SourceRange(0, 7)]);
    final explanation = await ai.create(
      selected,
      profile,
      await ai.settings(book),
    );
    await ai.save(explanation.update(content: '先前解释', status: 'complete'));
    final idea = await notes.add(
      book,
      '银狐是什么种族？',
      ['种族'],
      explanationId: explanation.id,
      excerpt: '先前解释',
    );
    await notes.saveDraft('new:$book:0', '尚未保存的点子');
    final run = await notes.createRun(
      bookId: book,
      ideaId: idea.id,
      kind: 'discussion',
      question: '讨论',
      snapshot: jsonEncode({
        'notes': [idea.snapshot()],
      }),
      settings: '{}',
      model: 'local',
    );
    await notes.output(run.id, '**部分输出**', 'running', '', 12);
    final keyFile = File(p.join(root.path, 'secrets', 'one.secret'));
    await keyFile.parent.create();
    await keyFile.writeAsString('test-credential-must-not-be-in-backup');
    final archive = await service.create(work('copy'));
    expect(
      latin1.decode(await archive.readAsBytes()),
      isNot(contains('test-credential-must-not-be-in-backup')),
    );
    final preview = await service.inspect(archive);
    expect(preview.books, 1);
    expect(preview.ideas, 1);
    expect(
      (await activeLibrary(root)).path,
      root.path,
    ); // inspection isn't activation
    expect(
      await Directory(p.join(preview.directory, 'secrets')).exists(),
      false,
    );
    final restored = ReaderStore(
      File(p.join(preview.directory, 'reader.sqlite')),
    );
    try {
      final row = (await restored.books()).single;
      expect(await File(row.path).readAsString(), text);
      expect(p.isWithin(preview.directory, row.path), true);
      expect((await restored.selection(book, 0, text.length)).text, text);
      expect((await restored.readingState(book)).offset, 8);
      expect((await restored.quotes(book)).single.text, selected.text);
      expect((await restored.readRanges(book, 0, text.length)).single.end, 7);
      expect(
        (await AiRepository(restored).history(book)).single.content,
        '先前解释',
      );
      expect((await AiRepository(restored).settings(book)).prompt, '只关注种族');
      expect((await AiRepository(restored).profiles()).single.id, 'one');
      expect(
        (await AiRepository(restored).profiles()).single.pricing!.toJson(),
        profile.pricing!.toJson(),
      );
      expect((await AiRepository(restored).settings(book)).taskPrompts, {
        AiTask.analysis: '整理动物设定',
      });
      final copied = IdeaRepository(restored);
      expect((await copied.byId(idea.id))!.explanationId, explanation.id);
      expect((await copied.run(run.id))!.status, 'paused');
      expect((await copied.run(run.id))!.content, '**部分输出**');
      expect(await copied.draft('new:$book:0'), '尚未保存的点子');
      await service.activate(preview);
      expect((await activeLibrary(root)).path, preview.directory);
      expect(
        (await notes.run(run.id))!.status,
        'running',
      ); // live original untouched
      expect(
        await File((await store.books()).single.path).readAsString(),
        text,
      );
      expect(await keyFile.exists(), true);
      // Restored generations can themselves be backed up and restored again.
      final next = LibraryBackup(restored, Directory(preview.directory), root);
      final second = await next.inspect(await next.create(work('second')));
      await next.activate(second);
      expect((await activeLibrary(root)).path, second.directory);
    } finally {
      await restored.close();
    }
  });

  test('all books and ideas are exported beyond UI page limits; JSON and Markdown retain every version', () async {
    final notes = IdeaRepository(store);
    for (var i = 0; i < 104; i++) {
      final original = File(p.join(root.path, 'originals', '${i + 101}.md'));
      await original.writeAsString('原文$i');
      await store.addBook('书$i', original.path);
    }
    for (var i = 0; i < 23; i++) {
      await notes.add(book, '点子$i', ['标签']);
    }
    final note = (await notes.list(bookId: book)).first;
    final first = await notes.createRun(
      bookId: book,
      ideaId: note.id,
      kind: 'discussion',
      question: '甲',
      snapshot: jsonEncode({
        'notes': [note.snapshot()],
      }),
      settings: '{}',
      model: 'local',
    );
    await notes.output(first.id, '旧回答', 'complete', '', null);
    final next = await notes.createRun(
      bookId: book,
      ideaId: note.id,
      parentId: first.id,
      kind: 'discussion',
      question: '乙',
      snapshot: '{}',
      settings: '{}',
      model: 'local',
    );
    await notes.output(next.id, '新回答', 'complete', '', null);
    for (var version = 0; version < 24; version++) {
      await notes.edit(
        note.id,
        title: '修改标题$version',
        body: '修改正文$version',
        tags: ['标签'],
      );
    }
    await notes.favorite(note.id, true);
    final jsonFile = await exportIdeas(store, work('json'), json: true);
    final data = jsonDecode(await jsonFile.readAsString());
    expect((data['ideas'] as List).length, 23);
    expect((data['runs'] as List).length, 2);
    expect(data['runs'][1]['parent_id'], first.id);
    expect((data['revisions'] as List).length, 24);
    expect(data['revisions'].first['body'], '点子22');
    expect(data['revisions'].last['body'], '修改正文22');
    final md = await (await exportIdeas(
      store,
      work('md'),
      bookId: book,
    )).readAsString();
    expect(md, contains('> 点子0'));
    expect(md, contains('> 点子22'));
    expect(md, contains('旧回答'));
    expect(md, contains('新回答'));
    expect(md, contains('修改正文23'));
    expect(md, contains('修改前版本'));
    final copy = await service.inspect(await service.create(work('many')));
    expect(copy.books, 105);
    expect(copy.ideas, 23);
  });

  test('corruption, truncation, trailing data and path traversal never activate or escape staging', () async {
    final bytes = await (await service.create(work('good'))).readAsBytes();
    for (final mutation in [
      'corrupt',
      'truncate',
      'trailing',
      'traversal',
      'duplicate',
    ]) {
      var changed = Uint8List.fromList(bytes);
      if (mutation == 'corrupt') {
        final headerSize = ByteData.sublistView(
          changed,
          8,
          12,
        ).getUint32(0, Endian.little);
        final first = 12 + headerSize;
        final entrySize = ByteData.sublistView(
          changed,
          first,
          first + 4,
        ).getUint32(0, Endian.little);
        changed[first + 4 + entrySize + 100] ^= 1;
      } else if (mutation == 'truncate') {
        changed = changed.sublist(0, changed.length - 13);
      } else if (mutation == 'trailing') {
        changed = Uint8List.fromList([...changed, 0]);
      } else if (mutation == 'duplicate') {
        final metadataSize = ByteData.sublistView(
          changed,
          8,
          12,
        ).getUint32(0, Endian.little);
        final start = 12 + metadataSize;
        final entrySize = ByteData.sublistView(
          changed,
          start,
          start + 4,
        ).getUint32(0, Endian.little);
        final entry = jsonDecode(
          utf8.decode(changed.sublist(start + 4, start + 4 + entrySize)),
        );
        final end = start + 4 + entrySize + (entry['length'] as int);
        changed = Uint8List.fromList([
          ...changed.sublist(0, end),
          ...changed.sublist(start),
        ]);
      } else {
        // Replace the first entry name with an equally long invalid/duplicate
        // path. A malicious name is rejected before any file is written.
        final name = ascii.encode('reader.sqlite');
        final offset = latin1.decode(changed).indexOf('reader.sqlite');
        const replacement = '../evil-files';
        expect(replacement.length, name.length);
        changed.setRange(
          offset,
          offset + name.length,
          ascii.encode(replacement),
        );
      }
      final bad = File(p.join(root.path, '$mutation.bandu'));
      await bad.writeAsBytes(changed);
      await expectLater(service.inspect(bad), throwsA(isA<FormatException>()));
      expect((await activeLibrary(root)).path, root.path);
      expect((await store.selection(book, 0, text.length)).text, text);
    }
    final staged = Directory(p.join(root.path, 'restored-libraries'));
    expect(await staged.list().length, 0);
    expect(await File(p.join(root.path, 'evil-files')).exists(), false);
  });

  test('missing originals fail a full backup; disk categories count nested cache and retained copies once', () async {
    Future<void> write(String name, String body) async {
      final file = File(p.join(root.path, name));
      await file.parent.create(recursive: true);
      await file.writeAsString(body);
    }

    await write('originals/.bandu-epub-cache/cover', '12345');
    await write('migration-backups/old.sqlite', '123');
    await write('restored-libraries/restore-1/example', '1234567');
    final usage = await libraryDiskUsage(root, root);
    expect(usage['图片缓存'], 5);
    expect(usage['升级快照'], 3);
    expect(usage['保留书库与待恢复数据'], 7);
    expect(usage['原始书籍'], utf8.encode(text).length);
    await File((await store.books()).single.path).delete();
    await expectLater(
      service.create(work('missing')),
      throwsA(isA<FormatException>()),
    );
    expect((await activeLibrary(root)).path, root.path);
  });
}
