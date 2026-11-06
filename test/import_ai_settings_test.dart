import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late AiRepository ai;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-import-ai-');
    originals = await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    ai = AiRepository(store);
    for (final id in ['default', 'chosen']) {
      await ai.saveProfile(
        ApiProfile(
          id: id,
          name: id,
          baseUrl: 'https://example.invalid',
          model: 'synthetic',
          isDefault: id == 'default',
        ),
      );
    }
  });
  tearDown(() => store.close());
  Stream<List<int>> bytes(String text) => Stream.value(utf8.encode(text));
  Future<void> noTasks() async {
    expect((await store.usageTotals()).attempts, 0);
    for (final table in ['analysis_jobs', 'reports', 'ai_explanations']) {
      final count =
          (await store
                  .customSelect('SELECT COUNT(*) n FROM $table')
                  .getSingle())
              .read<int>('n');
      expect(count, 0, reason: table);
    }
  }

  for (final mode in ['none', 'asRead', 'full']) {
    test(
      'precommit import saves $mode and selected API without starting work',
      () async {
        final imported = await BookImportJob(store, originals).run(
          '合成.txt',
          bytes('第一章\n银狐在桥边。'),
          settings: ImportReviewSettings(
            profileId: 'chosen',
            analysisMode: mode,
            overrideAi: true,
          ),
        );
        expect(
          imported.status,
          BookImportStatus.imported,
          reason: imported.error,
        );
        expect((await ai.settings(imported.bookId!)).profileId, 'chosen');
        expect((await store.analysisOptions(imported.bookId!)).mode, mode);
        await noTasks();
      },
    );
  }

  test(
    'new book resolves default API once and retains default asRead mode',
    () async {
      final imported = await BookImportJob(
        store,
        originals,
      ).run('默认.txt', bytes('默认原文。'), settings: const ImportReviewSettings());
      expect(
        imported.status,
        BookImportStatus.imported,
        reason: imported.error,
      );
      expect((await ai.settings(imported.bookId!)).profileId, 'default');
      await ai.saveProfile(
        const ApiProfile(
          id: 'chosen',
          name: 'chosen',
          baseUrl: 'https://example.invalid',
          model: 'synthetic',
          isDefault: true,
        ),
      );
      expect((await ai.settings(imported.bookId!)).profileId, 'default');
      expect((await store.analysisOptions(imported.bookId!)).mode, 'asRead');
      await noTasks();
    },
  );

  test(
    'missing explicit API fails before creating or pausing canonical sources',
    () async {
      var paused = false;
      final result = await BookImportJob(store, originals).run(
        '缺失.txt',
        bytes('不会发布的原文。'),
        settings: const ImportReviewSettings(profileId: 'removed'),
        beforeSourceUpdate: (_) async => paused = true,
      );
      expect(result.status, BookImportStatus.failed);
      expect(result.error, contains('API 已移除'));
      expect(result.bookId, isNull);
      expect(await store.books(), isEmpty);
      expect(paused, false);
      expect(await originals.list().toList(), isEmpty);
      await noTasks();
    },
  );

  test(
    'source update inherits choices unless import override is explicit',
    () async {
      final first = await BookImportJob(store, originals).run(
        '同名.txt',
        bytes('旧版原文。'),
        settings: const ImportReviewSettings(
          profileId: 'chosen',
          analysisMode: 'full',
          overrideAi: true,
        ),
      );
      final next = await BookImportJob(store, originals).run(
        '同名.txt',
        bytes('新版原文有改变。'),
        updateBookId: first.bookId,
        settings: const ImportReviewSettings(),
      );
      expect(next.status, BookImportStatus.imported, reason: next.error);
      expect((await ai.settings(next.bookId!)).profileId, 'chosen');
      expect((await store.analysisOptions(next.bookId!)).mode, 'full');
      final last = await BookImportJob(store, originals).run(
        '同名.txt',
        bytes('第三版原文再次改变。'),
        updateBookId: next.bookId,
        settings: const ImportReviewSettings(
          profileId: 'default',
          analysisMode: 'none',
          overrideAi: true,
        ),
      );
      expect(last.status, BookImportStatus.imported, reason: last.error);
      expect((await ai.settings(last.bookId!)).profileId, 'default');
      expect((await store.analysisOptions(last.bookId!)).mode, 'none');
      expect((await ai.settings(first.bookId!)).profileId, 'chosen');
      expect((await store.analysisOptions(first.bookId!)).mode, 'full');
      await noTasks();
    },
  );

  test('import without an API can bind the first later default without losing its analysis choice', () async {
    await ai.deleteProfile('default');
    await ai.deleteProfile('chosen');
    final imported = await BookImportJob(store, originals).run(
      '稍后配置.txt',
      bytes('没有接口也能阅读。'),
      settings: const ImportReviewSettings(
        analysisMode: 'full',
        overrideAi: true,
      ),
    );
    expect(imported.status, BookImportStatus.imported, reason: imported.error);
    expect((await ai.settings(imported.bookId!)).profileId, isNull);
    await ai.saveProfile(
      const ApiProfile(
        id: 'later',
        name: '后来配置',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
        isDefault: true,
      ),
    );
    expect((await ai.settings(imported.bookId!)).profileId, 'later');
    expect((await store.analysisOptions(imported.bookId!)).mode, 'full');
    await noTasks();
  });

  test('source update without an API defers default binding and preserves version preferences', () async {
    await ai.deleteProfile('default');
    await ai.deleteProfile('chosen');
    final first = await BookImportJob(store, originals).run(
      '稍后更新.txt',
      bytes('没有接口的旧版原文。'),
      settings: const ImportReviewSettings(
        analysisMode: 'full',
        overrideAi: true,
      ),
    );
    expect(first.status, BookImportStatus.imported, reason: first.error);
    final firstId = first.bookId!;
    expect((await ai.settings(firstId)).profileId, isNull);
    expect((await ai.settings(firstId)).strict, true);
    final shelf = ShelfRepository(store, root);
    const reading = ReadingOptions(
      font: 'serif',
      lineHeight: 2.1,
      paragraphGap: 1.1,
      margin: 32,
      hideUnreadTitles: true,
      firstLineIndent: 2,
    );
    await shelf.saveReading(firstId, reading);
    await store.saveAnalysisOptions(firstId, 'full', '保留人物关系方向');

    final next = await BookImportJob(store, originals).run(
      '稍后更新.txt',
      bytes('没有接口的新版原文有所改变。'),
      updateBookId: firstId,
      settings: const ImportReviewSettings(
        profileId: null,
        analysisMode: 'none',
        overrideAi: true,
      ),
    );
    expect(next.status, BookImportStatus.imported, reason: next.error);
    final nextId = next.bookId!;
    expect(nextId, isNot(firstId));
    expect((await ai.settings(nextId)).profileId, isNull);
    expect(await shelf.reading(firstId), reading);
    expect(await shelf.reading(nextId), reading);
    expect((await store.analysisOptions(firstId)).mode, 'full');
    expect((await store.analysisOptions(nextId)).mode, 'none');
    expect((await store.analysisOptions(nextId)).focus, '保留人物关系方向');
    await noTasks();

    await ai.saveProfile(
      const ApiProfile(
        id: 'later',
        name: '后来配置',
        baseUrl: 'https://example.invalid',
        model: 'synthetic',
        isDefault: true,
      ),
    );
    expect((await ai.settings(nextId)).profileId, 'later');
    expect((await ai.settings(firstId)).profileId, 'later');
    expect((await store.analysisOptions(nextId)).mode, 'none');

    // Save AI preferences after deferred binding; an existing null-profile
    // settings row deliberately remains isolated from later defaults.
    const preferences = CompanionSettings(
      profileId: 'later',
      strict: false,
      prompt: '只讨论当前给出的原文',
      length: '简短',
      historicalRead: true,
      recall: false,
    );
    await ai.saveSettings(nextId, preferences);
    final last = await BookImportJob(store, originals).run(
      '稍后更新.txt',
      bytes('已配置接口后的第三版原文。'),
      updateBookId: nextId,
      settings: const ImportReviewSettings(
        profileId: null,
        analysisMode: 'full',
        overrideAi: true,
      ),
    );
    expect(last.status, BookImportStatus.imported, reason: last.error);
    final lastId = last.bookId!;
    expect((await ai.settings(nextId)).toJson(), preferences.toJson());
    expect((await ai.settings(lastId)).toJson(), preferences.toJson());
    expect((await ai.settings(firstId)).strict, true);
    expect((await ai.settings(firstId)).prompt, isEmpty);
    expect(await shelf.reading(firstId), reading);
    expect(await shelf.reading(nextId), reading);
    expect(await shelf.reading(lastId), reading);
    expect((await store.analysisOptions(firstId)).mode, 'full');
    expect((await store.analysisOptions(nextId)).mode, 'none');
    expect((await store.analysisOptions(lastId)).mode, 'full');
    expect((await store.analysisOptions(lastId)).focus, '保留人物关系方向');
    await noTasks();
  });

  test(
    'per-file review overrides batch choices before canonical publication',
    () async {
      final imported = await BookImportJob(store, originals).run(
        '逐本.txt',
        bytes('逐本确认。'),
        settings: const ImportReviewSettings(
          profileId: 'default',
          analysisMode: 'full',
          overrideAi: true,
        ),
        reviewImport: (_, _, defaults) async {
          expect(await store.books(), isEmpty);
          expect(defaults.analysisMode, 'full');
          expect(defaults.profileId, 'default');
          return defaults.copyWith(profileId: 'chosen', analysisMode: 'none');
        },
      );
      expect(
        imported.status,
        BookImportStatus.imported,
        reason: imported.error,
      );
      expect((await ai.settings(imported.bookId!)).profileId, 'chosen');
      expect((await store.analysisOptions(imported.bookId!)).mode, 'none');
      await noTasks();
    },
  );
}
