import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/quota_policy.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/restore_identity_map.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/template_validation.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

void main() {
  late Directory root, originals;
  late ReaderStore store;
  late AiRepository ai;
  late CompanionTemplateRepository templates;
  var serial = 0;
  setUp(() async {
    final parent = await Directory('D:/codex-toolchains/temp/bandu')
        .create(recursive: true);
    root = await parent.createTemp('template-preferences-v058-');
    originals = await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
    ai = AiRepository(store);
    templates = CompanionTemplateRepository(ai);
  });
  // Retain owned evidence fixtures; no test cleanup deletes directories.
  tearDown(() => store.close());
  Future<int> seed([String text = '银狐在桥边等候。林舟走向河岸。']) async {
    final name = 'source-${serial++}.txt';
    final file = File('${originals.path}/$name');
    final data = utf8.encode(text);
    await file.writeAsBytes(data);
    final id = await store.addBook(name, file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      name,
      'txt',
      SourceFingerprint('${sha256.convert(data)}', data.length),
    );
    return id;
  }

  CompanionTemplateEntry entry({
    String name = '完整偏好',
    bool isDefault = false,
    Set<TemplateField> fields = const {
      ...templateAiFields,
      ...templateReadingFields,
      TemplateField.analysisMode,
    },
  }) => CompanionTemplateEntry(
    name: name,
    ai: const CompanionSettings(
      profileId: 'source-secret-identity',
      strict: false,
      historicalRead: true,
      recall: true,
      prompt: '关注生态与叙事',
      tone: '自定义：温和而准确',
      length: '深入',
      extension: '深入讨论',
      intents: ['语言辅助'],
      taskPrompts: {AiTask.explanation: '举原文可见的例子'},
    ),
    reading: const ReadingOptions(
      font: 'serif',
      lineHeight: 2.2,
      paragraphGap: 1.4,
      margin: 40,
      firstLineIndent: 2,
      foreground: 0xff102030,
      background: 0xfff1e2d3,
    ),
    fontSize: 27,
    analysisMode: 'full',
    fields: fields,
    isDefault: isDefault,
  );
  Future<void> profile(String id, {bool isDefault = true}) => ai.saveProfile(
    ApiProfile(
      id: id,
      name: id,
      baseUrl: 'https://example.invalid',
      model: 'synthetic',
      isDefault: isDefault,
    ),
  );
  Future<void> noWork() async {
    for (final table in [
      'analysis_jobs',
      'reports',
      'ai_explanations',
      'ai_usage_attempts',
    ]) {
      expect(
        (await store.customSelect('SELECT COUNT(*) n FROM $table').getSingle())
            .read<int>('n'),
        0,
        reason: table,
      );
    }
  }

  Stream<List<int>> bytes(String text) => Stream.value(utf8.encode(text));

  test('field subset copies typography including font size without moving source or granting read access', () async {
    final id = await seed();
    final shelf = ShelfRepository(store, root);
    await shelf.saveReading(
      id,
      const ReadingOptions(font: 'sans', hideUnreadTitles: true, margin: 12),
    );
    await store.saveReadingState(
      id,
      const ReadingState(offset: 7, fontSize: 18, chapterOrdinal: 0),
      recordRead: false,
    );
    await store.markRead(id, [const SourceRange(0, 4)]);
    await store.saveQuote(await store.selection(id, 0, 2));
    await store.saveTextFilters(id, [const TextFilterRule('河岸')]);
    final filtersBefore = (await store.filterPolicy(id)).version;
    final before = await store.readRanges(id, 0, 20);
    final recency = (await shelf.byId(id))!.lastRead;
    await templates.applyTo([id], entry(), fields: templateReadingFields);
    final reading = await shelf.reading(id),
        state = await store.readingState(id);
    expect(reading.font, 'serif');
    expect(reading.lineHeight, 2.2);
    expect(reading.paragraphGap, 1.4);
    expect(reading.margin, 40);
    expect(reading.firstLineIndent, 2);
    expect(reading.foreground, 0xff102030);
    expect(reading.background, 0xfff1e2d3);
    expect(reading.hideUnreadTitles, true);
    expect(state.fontSize, 27);
    expect(state.offset, 7);
    expect(state.chapterOrdinal, 0);
    expect((await shelf.byId(id))!.lastRead, recency);
    expect(
      (await store.readRanges(id, 0, 20)).map((r) => [r.start, r.end]),
      before.map((r) => [r.start, r.end]),
    );
    expect((await store.quotes(id)).single.text, '银狐');
    expect((await store.selection(id, 0, 2)).text, '银狐');
    expect((await store.filterPolicy(id)).version, filtersBefore);
    expect(
      await store.customSelect('SELECT * FROM companion_settings').get(),
      isEmpty,
    );
    await noWork();
  });

  test('only selected AI fields change and protected target identities permissions and routing survive', () async {
    final id = await seed();
    const target = CompanionSettings(
      profileId: 'target',
      fallbackProfileId: 'backup',
      strict: true,
      historicalRead: false,
      recall: false,
      prompt: '目标提示',
      tone: '目标语气',
      taskRoutes: {
        AiTask.analysis: AiTaskRoute(
          profileId: 'analysis',
          model: 'target-model',
        ),
      },
      quota: AiQuotaPolicy(),
    );
    await ai.saveSettings(id, target);
    await store.saveAnalysisOptions(id, 'none', '原焦点');
    await templates.applyTo(
      [id],
      entry(),
      fields: {TemplateField.tone, TemplateField.analysisMode},
    );
    final after = await ai.settings(id);
    final expected = target.toJson()..['tone'] = entry().ai.tone;
    expect(after.toJson(), expected);
    expect((await store.analysisOptions(id)).mode, 'full');
    expect((await store.analysisOptions(id)).focus, '原焦点');
    expect((await store.readingState(id)).fontSize, 20);
    await noWork();
  });

  test('snapshot save defaults and clear remain independent and exclude credentials and permissions', () async {
    await templates.saveEntry(entry(isDefault: true));
    await templates.saveEntry(entry(name: '排版', fields: templateReadingFields));
    expect((await templates.defaultEntry())!.name, '完整偏好');
    final saved = (await templates.entries()).firstWhere(
      (e) => e.name == '完整偏好',
    );
    expect(saved.ai.profileId, isNull);
    expect(saved.ai.strict, true);
    expect(saved.ai.historicalRead, false);
    final encoded = jsonEncode(saved.toJson());
    expect(encoded, isNot(contains('source-secret-identity')));
    expect(saved.reading.font, 'serif');
    expect(saved.fontSize, 27);
    await templates.setDefault('排版');
    expect(
      (await templates.entries()).where((e) => e.isDefault).map((e) => e.name),
      ['排版'],
    );
    await templates.saveEntry(
      entry(name: '排版', fields: {TemplateField.fontSize}),
    );
    expect((await templates.defaultEntry())!.name, '排版');
    await templates.setDefault(null);
    expect(await templates.defaultEntry(), isNull);
    await noWork();
  });

  test('legacy flat templates retain safe AI-only meaning', () async {
    await store.customStatement('INSERT INTO companion_templates VALUES(?,?)', [
      '旧模板',
      jsonEncode(entry().ai.toJson()),
    ]);
    final old = (await templates.entries()).single;
    expect(old.fields, templateAiFields);
    expect(old.isDefault, false);
    expect(
      old
          .applyAi(const CompanionSettings(profileId: 'local'), old.fields)
          .profileId,
      'local',
    );
    expect(
      old.applyAi(const CompanionSettings(), old.fields).prompt,
      '关注生态与叙事',
    );
  });

  test('unbound local template preferences bind a future default once while explicit paused settings stay unbound', () async {
    final deferred = await seed(), explicit = await seed();
    await ai.saveSettings(explicit, const CompanionSettings(prompt: '明确未绑定'));
    await templates.applyTo(
      [deferred, explicit],
      entry(),
      fields: {TemplateField.prompt},
    );
    expect((await ai.settings(deferred)).profileId, isNull);
    await profile('first');
    expect((await ai.settings(deferred)).profileId, 'first');
    expect((await ai.settings(deferred)).prompt, entry().ai.prompt);
    expect((await ai.settings(explicit)).profileId, isNull);
    await profile('second');
    expect((await ai.settings(deferred)).profileId, 'first');
    final raw =
        (await store
                .customSelect(
                  'SELECT config FROM companion_settings WHERE book_id=?',
                  variables: [Variable(deferred)],
                )
                .getSingle())
            .read<String>('config');
    expect(jsonDecode(raw), isNot(contains('deferDefaultProfile')));
    await noWork();
  });

  test(
    'explicit settings save revokes the pending default binding metadata',
    () async {
      final id = await seed();
      await templates.applyTo([id], entry(), fields: {TemplateField.prompt});
      await ai.saveSettings(id, await ai.settings(id));
      await profile('later');
      expect((await ai.settings(id)).profileId, isNull);
      expect((await ai.settings(id)).prompt, entry().ai.prompt);
    },
  );

  test(
    'in-flight deferred resolution cannot overwrite an explicit settings save',
    () async {
      final id = await seed();
      await templates.applyTo([id], entry(), fields: {TemplateField.prompt});
      await profile('pool');
      final pending = ai.settings(id);
      await ai.saveSettings(
        id,
        const CompanionSettings(profileId: 'explicit', prompt: '明确保存的偏好'),
      );
      await pending;
      final after = await ai.settings(id);
      expect(after.profileId, 'explicit');
      expect(after.prompt, '明确保存的偏好');
      await profile('later');
      expect((await ai.settings(id)).profileId, 'explicit');
    },
  );

  test('multi-target copy rolls back earlier writes when a target or lifecycle becomes invalid', () async {
    final one = await seed(), two = await seed();
    await ai.saveSettings(one, const CompanionSettings(prompt: '保留'));
    await expectLater(
      templates.applyTo([one, 99999], entry()),
      throwsStateError,
    );
    expect((await ai.settings(one)).prompt, '保留');
    expect((await store.readingState(one)).fontSize, 20);
    var checks = 0;
    await expectLater(
      templates.applyTo([one, two], entry(), canCommit: () => ++checks < 4),
      throwsFormatException,
    );
    expect((await ai.settings(one)).prompt, '保留');
    expect((await store.readingState(one)).fontSize, 20);
    expect(
      await store
          .customSelect(
            'SELECT * FROM companion_settings WHERE book_id=?',
            variables: [Variable(two)],
          )
          .get(),
      isEmpty,
    );
  });

  test('new import snapshots default preferences and template mode without starting AI', () async {
    await profile('local');
    await templates.saveEntry(entry(isDefault: true));
    final result = await BookImportJob(store, originals).run(
      '新书.txt',
      bytes('第一章\n独立的新书原文。'),
      settings: const ImportReviewSettings(),
      reviewImport: (_, _, settings) async {
        expect(
          await store.books(),
          isEmpty,
          reason: 'review must precede canonical insert',
        );
        expect(settings.templateName, isNull);
        return settings;
      },
    );
    expect(result.status, BookImportStatus.imported, reason: result.error);
    final id = result.bookId!;
    expect((await ai.settings(id)).prompt, entry().ai.prompt);
    expect((await ai.settings(id)).profileId, 'local');
    expect((await ShelfRepository(store, root).reading(id)).font, 'serif');
    expect((await store.readingState(id)).fontSize, 27);
    expect((await store.analysisOptions(id)).mode, 'full');
    await templates.delete('完整偏好');
    expect((await ai.settings(id)).prompt, entry().ai.prompt);
    await noWork();
  });

  test(
    'a stale displayed template snapshot cannot silently apply a newer default',
    () async {
      await templates.saveEntry(entry(isDefault: true));
      final confirmed = ImportReviewSettings(
        templateStamp: companionTemplateStamp(
          (await templates.defaultEntry())!,
        ),
      );
      await templates.setDefault(null);
      await templates.saveEntry(
        entry(name: '新默认', isDefault: true, fields: {TemplateField.margin}),
      );
      final result = await BookImportJob(
        store,
        originals,
      ).run('过期预览.txt', bytes('不允许套用未显示模板。'), settings: confirmed);
      expect(result.status, BookImportStatus.failed);
      expect(result.error, contains('模板与已确认的预览不一致'));
      expect(result.bookId, isNull);
      expect(await store.books(), isEmpty);
      expect(await originals.list().toList(), isEmpty);
      await noWork();
    },
  );

  test('per-book none and field subsets override a shared default; explicit API and mode win', () async {
    await profile('local');
    await profile('chosen', isDefault: false);
    await templates.saveEntry(entry(isDefault: true));
    final none = await BookImportJob(store, originals).run(
      '不用.txt',
      bytes('不用模板的原文。'),
      settings: const ImportReviewSettings(templateName: ''),
    );
    expect(none.status, BookImportStatus.imported, reason: none.error);
    expect(
      (await ai.settings(none.bookId!)).prompt,
      const CompanionSettings().prompt,
    );
    expect((await store.readingState(none.bookId!)).fontSize, 20);
    final subset = await BookImportJob(store, originals).run(
      '逐本.txt',
      bytes('逐本覆盖原文。'),
      settings: const ImportReviewSettings(
        templateFields: {
          TemplateField.fontSize,
          TemplateField.prompt,
          TemplateField.analysisMode,
        },
        profileId: 'chosen',
        analysisMode: 'none',
        overrideAi: true,
      ),
    );
    expect(subset.status, BookImportStatus.imported, reason: subset.error);
    expect((await store.readingState(subset.bookId!)).fontSize, 27);
    expect(
      (await ShelfRepository(store, root).reading(subset.bookId!)).font,
      'sans',
    );
    expect((await ai.settings(subset.bookId!)).profileId, 'chosen');
    expect((await ai.settings(subset.bookId!)).prompt, entry().ai.prompt);
    expect((await store.analysisOptions(subset.bookId!)).mode, 'none');
    await noWork();
  });

  test('source update inherits old preferences by default and applies only explicitly selected template fields', () async {
    final first = await BookImportJob(
      store,
      originals,
    ).run('同名.txt', bytes('第一版原文。'), settings: const ImportReviewSettings());
    expect(first.status, BookImportStatus.imported, reason: first.error);
    await ai.saveSettings(
      first.bookId!,
      const CompanionSettings(prompt: '原书AI', profileId: 'old'),
    );
    await store.saveReadingState(
      first.bookId!,
      const ReadingState(offset: 2, fontSize: 18),
      recordRead: false,
    );
    await ShelfRepository(
      store,
      root,
    ).saveReading(first.bookId!, const ReadingOptions(margin: 12));
    await templates.saveEntry(entry(isDefault: true));
    final next = await BookImportJob(store, originals).run(
      '同名.txt',
      bytes('第二版原文完全不同。'),
      updateBookId: first.bookId,
      settings: ImportReviewSettings(templateStamp: 'f' * 64),
    );
    expect(next.status, BookImportStatus.imported, reason: next.error);
    expect((await ai.settings(next.bookId!)).prompt, '原书AI');
    expect(
      (await ShelfRepository(store, root).reading(next.bookId!)).margin,
      12,
    );
    final explicit = await BookImportJob(store, originals).run(
      '同名.txt',
      bytes('第三版原文也有修改。'),
      updateBookId: next.bookId,
      settings: const ImportReviewSettings(
        templateName: '完整偏好',
        templateFields: {TemplateField.margin},
      ),
    );
    expect(explicit.status, BookImportStatus.imported, reason: explicit.error);
    expect(
      (await ShelfRepository(store, root).reading(explicit.bookId!)).margin,
      40,
    );
    expect((await ai.settings(explicit.bookId!)).prompt, '原书AI');
    expect((await ai.settings(explicit.bookId!)).profileId, 'old');
    await noWork();
  });

  test('cancel missing template and changed template fail before canonical rows or old work pause', () async {
    await templates.saveEntry(entry(isDefault: true));
    final cancelled = await BookImportJob(
      store,
      originals,
    ).run('取消.txt', bytes('取消原文。'), reviewImport: (_, _, _) async => null);
    expect(cancelled.status, BookImportStatus.skipped);
    final missing = await BookImportJob(store, originals).run(
      '缺少.txt',
      bytes('缺少模板原文。'),
      settings: const ImportReviewSettings(templateName: '移除'),
    );
    expect(missing.status, BookImportStatus.failed);
    expect(missing.error, contains('模板已移除'));
    final changed = await BookImportJob(store, originals).run(
      '变化.txt',
      bytes('变化原文。'),
      reviewImport: (_, _, settings) async {
        await templates.setDefault(null);
        return settings;
      },
    );
    expect(changed.status, BookImportStatus.failed);
    expect(changed.error, contains('默认模板在预览期间发生变化'));
    expect(await store.books(), isEmpty);
    expect(await originals.list().toList(), isEmpty);
    await noWork();
  });

  test('typed restore codec maps nested font and legacy API refs and strips inbound default binding', () {
    final font = 'local:${'1' * 64}', mapped = 'local:${'2' * 64}';
    final config = entry(isDefault: true).toJson();
    (config['_template'] as Map)['reading'] = ReadingOptions(
      font: font,
    ).toJson()..remove('hideUnreadTitles');
    config['profileId'] = 'p';
    config['deferDefaultProfile'] = true;
    final row = {'name': '模板', 'config': jsonEncode(config)};
    expect(
      RestoreRowCodec.references('companion_templates', row),
      containsAll([
        RestoreReference('local_fonts', font),
        const RestoreReference('api_profiles', 'p'),
      ]),
    );
    final result = RestoreRowCodec.rewrite(
      'companion_templates',
      row,
      RestoreIdentityMaps(
        ids: {
          'companion_templates': {'模板': '副本'},
          'api_profiles': {'p': 'new_p'},
          'local_fonts': {font: mapped},
        },
      ),
    );
    final decoded = jsonDecode(result['config'] as String) as Map;
    expect(decoded['profileId'], 'new_p');
    expect(decoded.containsKey('deferDefaultProfile'), false);
    expect(decoded['_template']['reading']['font'], mapped);
    expect(decoded['_template']['isDefault'], false);
    final settings = RestoreRowCodec.rewrite(
      'companion_settings',
      {
        'book_id': 1,
        'config': jsonEncode({
          ...const CompanionSettings().toJson(),
          'deferDefaultProfile': true,
        }),
      },
      const RestoreIdentityMaps(
        ids: {
          'books': {1: 2},
        },
      ),
    );
    expect(
      jsonDecode(settings['config'] as String),
      isNot(contains('deferDefaultProfile')),
    );
  });

  test('a missing selected font fails before pausing or publishing an updated source', () async {
    final first = await BookImportJob(
      store,
      originals,
    ).run('字体目标.txt', bytes('原版完整文字。'));
    expect(first.status, BookImportStatus.imported, reason: first.error);
    final config = entry(isDefault: true).toJson();
    (config['_template'] as Map)['reading']['font'] = 'local:${'a' * 64}';
    await store.customStatement('INSERT INTO companion_templates VALUES(?,?)', [
      '完整偏好',
      jsonEncode(config),
    ]);
    var paused = false;
    final failed = await BookImportJob(store, originals).run(
      '字体目标.txt',
      bytes('不会发布的新版。'),
      updateBookId: first.bookId,
      settings: const ImportReviewSettings(templateName: '完整偏好'),
      beforeSourceUpdate: (_) async => paused = true,
    );
    expect(failed.status, BookImportStatus.failed);
    expect(failed.error, contains('本地字体不可用'));
    expect(failed.bookId, isNull);
    expect(paused, false);
    expect((await store.books()).single.id, first.bookId);
    expect((await store.books()).single.state, 'ready');
    expect((await store.bookVersion(first.bookId!)).isCurrent, true);
    expect((await store.selection(first.bookId!, 0, 7)).text, '原版完整文字。');
  });

  test('restore semantic validation rejects duplicate defaults hidden wrapper fields and missing font identities', () {
    final db = sql.sqlite3.openInMemory();
    try {
      db.execute(
        'CREATE TABLE companion_templates(name TEXT PRIMARY KEY,config TEXT)',
      );
      db.execute('CREATE TABLE local_fonts(id TEXT PRIMARY KEY)');
      db.execute(
        'CREATE TABLE companion_settings(book_id INTEGER PRIMARY KEY,config TEXT)',
      );
      final config = entry(isDefault: true).toJson();
      db.execute('INSERT INTO companion_templates VALUES(?,?)', [
        '一',
        jsonEncode(config),
      ]);
      validateCompanionTemplates(db);
      db.execute('INSERT INTO companion_templates VALUES(?,?)', [
        '二',
        jsonEncode(config),
      ]);
      expect(() => validateCompanionTemplates(db), throwsFormatException);
      db.execute("DELETE FROM companion_templates WHERE name='二'");
      (config['_template'] as Map)['sourceOffset'] = 10;
      db.execute('UPDATE companion_templates SET config=?', [
        jsonEncode(config),
      ]);
      expect(() => validateCompanionTemplates(db), throwsFormatException);
      (config['_template'] as Map).remove('sourceOffset');
      (config['_template'] as Map)['reading']['font'] = 'local:${'b' * 64}';
      db.execute('UPDATE companion_templates SET config=?', [
        jsonEncode(config),
      ]);
      expect(() => validateCompanionTemplates(db), throwsFormatException);
      (config['_template'] as Map)['reading']['font'] = 'sans';
      db.execute('UPDATE companion_templates SET config=?', [
        jsonEncode(config),
      ]);
      db.execute('INSERT INTO companion_settings VALUES(?,?)', [
        1,
        jsonEncode({
          ...const CompanionSettings(profileId: 'local').toJson(),
          'deferDefaultProfile': true,
        }),
      ]);
      expect(() => validateCompanionTemplates(db), throwsFormatException);
    } finally {
      db.close();
    }
  });

  test('full backup preserves template defaults and selective restore preserves book typography and local globals without borrowing credentials', () async {
    final id = await seed();
    final font = await store.importLocalFont(
      '模板字体.ttf',
      await File('assets/fonts/BanduReportSC-Regular.ttf').readAsBytes(),
    );
    await ShelfRepository(
      store,
      root,
    ).saveReading(id, ReadingOptions(font: font.id, margin: 36));
    await store.saveReadingState(
      id,
      const ReadingState(offset: 3, fontSize: 25),
      recordRead: false,
    );
    final saved = await templates.capture(
      '可携带模板',
      id,
      const CompanionSettings(prompt: '离线风格'),
    );
    await templates.saveEntry(saved.copyWith(isDefault: true));
    await templates.applyTo([id], saved, fields: {TemplateField.prompt});
    final backup = LibraryBackup(store, root, root);
    final preview = await backup.inspect(
      await backup.create(Directory('${root.path}/backup')),
    );
    final full = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      final restored = (await CompanionTemplateRepository(
        AiRepository(full),
      ).entries()).single;
      expect(restored.isDefault, true);
      expect(restored.reading.font, font.id);
      expect(restored.fontSize, 25);
      expect(
        await full.localFontBytes(font.id),
        await store.localFontBytes(font.id),
      );
      expect((await AiRepository(full).settings(id)).prompt, '离线风格');
    } finally {
      await full.close();
    }
    // This is synthetic local state created only after the incoming archive.
    await profile('local');
    await templates.setDefault(null);
    await templates.saveEntry(entry(name: '本机默认', isDefault: true));
    final localTemplates = {
      for (final template in await templates.entries())
        template.name: template.toJson(),
    };
    final secret = File('${root.path}/secrets/local.secret');
    await secret.parent.create();
    await secret.writeAsString('synthetic-local-ciphertext');
    final selective = SelectiveRestore(store, root, root);
    final catalog = await selective.catalog(preview);
    final review = await selective.review(preview, [
      RestoreDecision(
        familyId: catalog.incoming.single.id,
        action: RestoreAction.copy,
      ),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await selective.prepare(preview, review);
    final copied = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final repository = CompanionTemplateRepository(AiRepository(copied));
      expect((await repository.defaultEntry())!.name, '本机默认');
      expect(
        {
          for (final template in await repository.entries())
            template.name: template.toJson(),
        },
        localTemplates,
        reason:
            'unreferenced global templates are not selected book dependencies',
      );
      final newBook = (await copied.books()).singleWhere(
        (book) => book.id != id,
      );
      expect(
        (await AiRepository(copied).settings(newBook.id)).profileId,
        isNull,
        reason: 'incoming deferred settings must not bind the local API/key',
      );
      expect((await AiRepository(copied).settings(newBook.id)).prompt, '离线风格');
      expect((await copied.readingState(newBook.id)).offset, 3);
      expect((await copied.readingState(newBook.id)).fontSize, 25);
      expect(
        (await ShelfRepository(copied, root).reading(newBook.id)).font,
        font.id,
      );
      expect(
        await copied.localFontBytes(font.id),
        await store.localFontBytes(font.id),
      );
      expect((await copied.selection(newBook.id, 0, 2)).text, '银狐');
      expect(
        await File('${merged.directory}/secrets/local.secret').readAsString(),
        'synthetic-local-ciphertext',
      );
      expect((await copied.usageTotals()).attempts, 0);
    } finally {
      await copied.close();
    }
    expect(await secret.readAsString(), 'synthetic-local-ciphertext');
  });

  test('full and selective restore keep legacy template API references typed and isolated from colliding local credentials', () async {
    final id = await seed();
    await profile('shared');
    const legacy = CompanionSettings(
      profileId: 'shared',
      fallbackProfileId: 'shared',
      prompt: '旧模板偏好',
      taskRoutes: {AiTask.explanation: AiTaskRoute(profileId: 'shared')},
    );
    await ai.saveSettings(id, legacy);
    await store.customStatement('INSERT INTO companion_templates VALUES(?,?)', [
      '旧接口模板',
      jsonEncode(legacy.toJson()),
    ]);
    await templates.saveEntry(entry(name: '新安全模板', isDefault: true));
    final backup = LibraryBackup(store, root, root);
    final preview = await backup.inspect(
      await backup.create(Directory('${root.path}/profile-backup')),
    );
    final full = ReaderStore(File('${preview.directory}/reader.sqlite'));
    try {
      final entries = await CompanionTemplateRepository(AiRepository(full))
          .entries();
      expect(
        entries.singleWhere((e) => e.name == '旧接口模板').ai.profileId,
        'shared',
      );
      expect(
        entries.singleWhere((e) => e.name == '新安全模板').ai.profileId,
        isNull,
      );
      expect(
        (await AiRepository(full).settings(id))
            .taskRoutes[AiTask.explanation]!
            .profileId,
        'shared',
      );
    } finally {
      await full.close();
    }
    await ai.saveProfile(
      const ApiProfile(
        id: 'shared',
        name: '本机接口',
        baseUrl: 'https://local.example.invalid',
        model: 'local',
        isDefault: true,
      ),
    );
    await templates.setDefault(null);
    await templates.saveEntry(entry(name: '本机新书默认', isDefault: true));
    final localTemplates = {
      for (final template in await templates.entries())
        template.name: template.toJson(),
    };
    final secret = File('${root.path}/secrets/shared.secret');
    await secret.parent.create();
    await secret.writeAsString('synthetic-local-key-ciphertext');
    final selective = SelectiveRestore(store, root, root);
    final catalog = await selective.catalog(preview);
    final review = await selective.review(preview, [
      RestoreDecision(
        familyId: catalog.incoming.single.id,
        action: RestoreAction.copy,
      ),
    ]);
    expect(review.blockers, isEmpty);
    final merged = await selective.prepare(preview, review);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final repository = AiRepository(restored);
      final newBook = (await restored.books()).singleWhere((b) => b.id != id);
      final settings = await repository.settings(newBook.id);
      expect(settings.profileId, isNot('shared'));
      expect(settings.fallbackProfileId, settings.profileId);
      expect(
        settings.taskRoutes[AiTask.explanation]!.profileId,
        settings.profileId,
      );
      final entries = await CompanionTemplateRepository(repository).entries();
      expect(
        {for (final template in entries) template.name: template.toJson()},
        localTemplates,
        reason: 'selective restore preserves local global templates, including legacy references',
      );
      final retainedLegacy = entries.singleWhere((e) => e.name == '旧接口模板');
      expect(retainedLegacy.ai.profileId, 'shared');
      expect(retainedLegacy.ai.fallbackProfileId, 'shared');
      expect(
        retainedLegacy.ai.taskRoutes[AiTask.explanation]!.profileId,
        'shared',
      );
      expect(
        (await CompanionTemplateRepository(repository).defaultEntry())!.name,
        '本机新书默认',
      );
      expect(
        (await repository.profiles())
            .singleWhere((p) => p.id == 'shared')
            .baseUrl,
        'https://local.example.invalid',
      );
      expect(
        (await repository.profiles())
            .singleWhere((p) => p.id == settings.profileId)
            .baseUrl,
        'https://example.invalid',
      );
      expect(
        await File('${merged.directory}/secrets/shared.secret').readAsString(),
        'synthetic-local-key-ciphertext',
      );
      expect(
        await File('${merged.directory}/secrets/${settings.profileId}.secret')
            .exists(),
        false,
      );
      expect((await restored.usageTotals()).attempts, 0);
    } finally {
      await restored.close();
    }
  });
}
