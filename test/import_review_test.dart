import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:bandu_reader/core/chapter_pattern.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/widgets.dart' as pw;

import 'epub_ingest_test.dart' show fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, originals;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-import-review-');
    originals = await Directory('${root.path}/originals').create();
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    if (!root.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-import-review-')) {
      throw StateError('Unexpected test root');
    }
    await root.delete(recursive: true);
  });
  Future<File> textFile(String text, {String name = 'sample.txt'}) =>
      File('${root.path}/$name').writeAsString(text);
  Future<String> type(int book) async =>
      (await store
              .customSelect(
                'SELECT content_type FROM book_library WHERE book_id=?',
                variables: [Variable(book)],
              )
              .getSingle())
          .read<String>('content_type');

  test('canonical body, chapter coordinates and literal filtering are visible before active rows exist', () async {
    const text = '第一章 起点\n\n广告文字。银狐在桥边。\n\n第二章 远方\n\n继续走。';
    final file = await textFile(text);
    final preview = await ImportReviewJob().inspect(
      file,
      'sample.txt',
      const ImportReviewSettings(filterRules: [TextFilterRule('广告文字。')]),
    );
    expect(preview.rawText, text);
    expect(preview.filteredText, text.replaceFirst('广告文字。', ''));
    expect(preview.totalUnits, text.length);
    expect(preview.totalEntries, 2);
    expect(preview.entries.first.start, 0);
    expect(preview.entries.first.end, text.indexOf('第二章'));
    expect(preview.entries.last.start, text.indexOf('第二章'));
    expect(preview.entries.last.end, text.length);
    expect(preview.settings.contentType, isNull);
    expect(preview.resolvedContentType, 'novel');
    expect(await store.books(), isEmpty);
    expect(await originals.list().toList(), isEmpty);
    expect(await file.readAsString(), text);
  });

  test('preview limit preserves exact prefix across filter context and surrogate boundaries', () async {
    final text = '${'x' * 32766}广告ABC${'tail' * 4000}';
    final file = await textFile(text);
    final preview = await ImportReviewJob().inspect(
      file,
      'sample.txt',
      const ImportReviewSettings(
        filterRules: [TextFilterRule('广告ABC', ignoreWhitespace: false)],
      ),
    );
    expect(preview.rawText, text.substring(0, 32768));
    expect(preview.filteredText, 'x' * 32766);
    expect(preview.hiddenPreviewUnits, 2);
    expect(preview.previewTruncated, true);
    expect(preview.totalUnits, text.length);
    final emoji = '${'x' * 32767}😀后文';
    final next = await textFile(emoji, name: 'emoji.txt');
    final value = await ImportReviewJob().inspect(
      next,
      'emoji.txt',
      const ImportReviewSettings(),
    );
    expect(value.rawText, 'x' * 32767);
    expect(
      value.rawText.codeUnits.any((c) => c >= 0xd800 && c <= 0xdfff),
      false,
    );
  });

  test('full chapter total uses bounded first30 metadata rather than keeping all preview entries', () async {
    final text = [for (var i = 1; i <= 100; i++) 'Chapter $i\n\n正文 $i。\n\n']
        .join();
    final preview = await ImportReviewJob().inspect(
      await textFile(text),
      'sample.txt',
      const ImportReviewSettings(),
    );
    expect(preview.totalEntries, 100);
    expect(preview.entries, hasLength(30));
    expect(preview.entries.first.title, 'Chapter 1');
    expect(preview.entries.last.title, 'Chapter 30');
    expect(preview.entries.last.end, text.indexOf('Chapter 31'));
  });

  test('EPUB uses its native chapter metadata and canonical stream with filtered title/body', () async {
    final file = await fixture(
      root,
      documents: ['<h1>第一章 广告</h1><p>广告。银狐在桥边。</p>', '<h1>第二章</h1><p>继续。</p>'],
    );
    final preview = await ImportReviewJob().inspect(
      file,
      'novel.epub',
      const ImportReviewSettings(filterRules: [TextFilterRule('广告')]),
    );
    expect(preview.totalEntries, 2);
    expect(preview.rawText, contains('广告。银狐'));
    expect(preview.filteredText, isNot(contains('广告')));
    expect(preview.entries.first.title, isNot(contains('广告')));
    expect(preview.entries.first.path, 'OEBPS/Text/第0.xhtml');
    expect(preview.entries.last.end, preview.totalUnits);
    expect(await store.books(), isEmpty);
  });

  test('comic preview lists natural page order and bounds decoded thumbnail without AI or database rows', () async {
    final image = await File('test/fixtures/epub-image-only/green.png')
        .readAsBytes();
    final archive = Archive()
      ..add(ArchiveFile('page10.png', image.length, image))
      ..add(ArchiveFile('page2.png', image.length, image));
    final file = await File('${root.path}/comic.cbz')
        .writeAsBytes(ZipEncoder().encode(archive));
    final preview = await ImportReviewJob().inspect(
      file,
      'comic.cbz',
      const ImportReviewSettings(),
    );
    expect(preview.kind, 'comic');
    expect(preview.resolvedContentType, 'comic');
    expect(preview.totalEntries, 2);
    expect(preview.entries.map((p) => p.path), ['page2.png', 'page10.png']);
    expect(preview.firstPagePng, isNotEmpty);
    expect(await store.books(), isEmpty);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('cancel while reviewing a source update precedes AI pause and deletes only new staged original', () async {
    final old = await BookImportJob(
      store,
      originals,
    ).run('同名.txt', Stream.value(utf8.encode('旧原文')));
    final before = (await originals.list().toList()).map((f) => f.path).toSet();
    var pauses = 0;
    final result = await BookImportJob(store, originals).run(
      '同名.txt',
      Stream.value(utf8.encode('新原文')),
      updateBookId: old.bookId,
      settings: const ImportReviewSettings(),
      beforeSourceUpdate: (_) async {
        pauses++;
      },
      reviewImport: (file, name, defaults) async {
        expect(await file.exists(), true);
        expect((await store.books()).length, 1);
        expect(pauses, 0);
        return null;
      },
    );
    expect(result.status, BookImportStatus.skipped);
    expect(result.bookId, isNull);
    expect(pauses, 0);
    expect(
      (await originals.list().toList()).map((f) => f.path).toSet(),
      before,
    );
    expect((await store.bookVersion(old.bookId!)).isCurrent, true);
  });

  test('source updates inherit report type and prior filter/chapter settings unless explicitly overridden', () async {
    const rules = [TextFilterRule('广告')];
    const preferences = ChapterRulePreferences(pattern: r'^卷[0-9]+$');
    final old = await BookImportJob(store, originals).run(
      '同名.txt',
      Stream.value(utf8.encode('卷1\n广告旧原文。')),
      settings: const ImportReviewSettings(
        contentType: 'report',
        filterRules: rules,
        chapterPreferences: preferences,
      ),
    );
    expect(old.status, BookImportStatus.imported, reason: old.error);
    final update = await BookImportJob(store, originals).run(
      '同名.txt',
      Stream.value(utf8.encode('卷1\n广告新原文。\n卷2\n后文。')),
      updateBookId: old.bookId,
      settings: const ImportReviewSettings(),
      reviewImport: (file, name, defaults) async {
        expect(defaults.contentType, isNull);
        expect(defaults.inheritedContentType, 'report');
        expect(defaults.filterRules.single.text, '广告');
        expect(defaults.chapterPreferences.pattern, preferences.pattern);
        final preview = await ImportReviewJob().inspect(file, name, defaults);
        expect(preview.resolvedContentType, 'report');
        expect(preview.filteredText, isNot(contains('广告')));
        return defaults;
      },
    );
    expect(update.status, BookImportStatus.imported, reason: update.error);
    expect(update.updated, true);
    expect(await type(update.bookId!), 'report');
    expect((await store.filterPolicy(update.bookId!)).rules.single.text, '广告');
    expect((await store.chapters(update.bookId!)).map((c) => c.title), [
      '卷1',
      '卷2',
    ]);
    expect((await store.filterPolicy(old.bookId!)).rules.single.text, '广告');
    final explicit = await BookImportJob(store, originals).run(
      '同名.txt',
      Stream.value(utf8.encode('第一章 新方向\n广告仍在原文中。')),
      updateBookId: update.bookId,
      settings: const ImportReviewSettings(
        contentType: 'novel',
        overrideFilters: true,
        overrideChapters: true,
      ),
    );
    expect(explicit.status, BookImportStatus.imported, reason: explicit.error);
    expect(await type(explicit.bookId!), 'novel');
    expect((await store.filterPolicy(explicit.bookId!)).active, false);
    expect((await store.filterPolicy(update.bookId!)).active, true);
  });

  test('invalid custom chapter review fails before canonical rows or source-work pause', () async {
    for (final pattern in ['[', r'^不存在$']) {
      var pauses = 0;
      final result = await BookImportJob(store, originals).run(
        'sample.txt',
        Stream.value(utf8.encode('第一章\n正文')),
        settings: ImportReviewSettings(
          chapterPreferences: ChapterRulePreferences(pattern: pattern),
          overrideChapters: true,
        ),
        beforeSourceUpdate: (_) async {
          pauses++;
        },
      );
      expect(result.status, BookImportStatus.failed);
      expect(result.bookId, isNull);
      expect(pauses, 0);
      expect(await store.books(), isEmpty);
      expect(await originals.list().toList(), isEmpty);
    }
  });

  test('direct source update preflights inherited custom chapter rules before pausing old work', () async {
    final old = await BookImportJob(store, originals).run(
      'same.txt',
      Stream.value(utf8.encode('卷1\n旧原文。')),
      settings: const ImportReviewSettings(
        chapterPreferences: ChapterRulePreferences(pattern: r'^卷[0-9]+$'),
      ),
    );
    expect(old.status, BookImportStatus.imported, reason: old.error);
    final originalsBefore = (await originals.list().toList())
        .map((f) => f.path)
        .toSet();
    var pauses = 0;
    final update = await BookImportJob(store, originals).run(
      'same.txt',
      Stream.value(utf8.encode('第一章 新原文\n已没有旧目录标题。')),
      updateBookId: old.bookId,
      settings: const ImportReviewSettings(reviewEachFile: false),
      beforeSourceUpdate: (_) async => pauses++,
    );
    expect(update.status, BookImportStatus.failed);
    expect(update.bookId, isNull);
    expect(pauses, 0);
    expect((await store.books()).map((b) => b.id), [old.bookId]);
    expect(
      (await originals.list().toList()).map((f) => f.path).toSet(),
      originalsBefore,
    );
    expect((await store.bookVersion(old.bookId!)).isCurrent, true);
  });

  test('cancel and file change during review do not publish rows or retain staged file', () async {
    final job = BookImportJob(store, originals);
    final cancelled = await job.run(
      'sample.txt',
      Stream.value(utf8.encode('正文')),
      reviewImport: (file, name, settings) async {
        job.cancel();
        return settings;
      },
    );
    expect(cancelled.status, BookImportStatus.paused);
    expect(cancelled.bookId, isNull);
    final changed = await BookImportJob(store, originals).run(
      'sample.txt',
      Stream.value(utf8.encode('正文')),
      reviewImport: (file, name, settings) async {
        await file.writeAsString('被更改');
        return settings;
      },
    );
    expect(changed.status, BookImportStatus.failed);
    expect(changed.bookId, isNull);
    expect(await store.books(), isEmpty);
    expect(await originals.list().toList(), isEmpty);
  });

  test('shared defaults permit per-file override and ordinary MD report detection stays separate from novel data', () async {
    const shared = ImportReviewSettings(
      contentType: 'report',
      filterRules: [TextFilterRule('广告')],
      reviewEachFile: false,
    );
    final report = await BookImportJob(store, originals).run(
      'first.txt',
      Stream.value(utf8.encode('第一章\n广告正文。')),
      settings: shared,
    );
    final novel = await BookImportJob(store, originals).run(
      'second.txt',
      Stream.value(utf8.encode('第一章\n另一正文。')),
      settings: shared,
      reviewImport: (file, name, defaults) async =>
          defaults.copyWith(contentType: 'novel'),
    );
    expect(await type(report.bookId!), 'report');
    expect(await type(novel.bookId!), 'novel');
    final ordinary = await BookImportJob(store, originals).run(
      'renamed.md',
      Stream.value(utf8.encode('# 深度拆书报告\n\n普通导出重新导入后是独立报告。\n\n## 分节\n正文。')),
    );
    expect(ordinary.status, BookImportStatus.imported);
    expect(await type(ordinary.bookId!), 'report');
    expect(
      (await store.bookVersion(ordinary.bookId!)).familyId,
      isNot((await store.bookVersion(report.bookId!)).familyId),
    );
    final generic = await textFile('# 深度拆书报告\n小说正文而非伴读导出', name: 'generic.md');
    expect(await isOrdinaryBanduReport(generic, 'generic.md'), false);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('actual PDF creator metadata marks known exported reports without treating every PDF as a report', () async {
    Future<File> pdf(String creator, String filename) async {
      final doc = pw.Document(creator: creator);
      doc.addPage(pw.Page(build: (_) => pw.Text('Synthetic report page')));
      return File('${root.path}/$filename').writeAsBytes(await doc.save());
    }

    final exported = await pdf('伴读 · 结构化报告导出', 'renamed.pdf');
    final generic = await pdf('Generic PDF writer', 'generic.pdf');
    expect(await isOrdinaryBanduReport(exported, 'renamed.pdf'), true);
    expect(await isOrdinaryBanduReport(generic, 'generic.pdf'), false);
    expect(
      await resolveImportContentType(
        exported,
        'renamed.pdf',
        const ImportReviewSettings(),
      ),
      'report',
    );
    expect(
      await resolveImportContentType(
        exported,
        'renamed.pdf',
        const ImportReviewSettings(contentType: 'novel'),
      ),
      'novel',
    );
  });

  test('cancellation during streamed text preview stops without storing body or metadata', () async {
    final text = '正文。' * 100000;
    final job = ImportReviewJob();
    await expectLater(
      job.inspect(
        await textFile(text),
        'sample.txt',
        const ImportReviewSettings(),
        onProgress: (_) => job.cancel(),
      ),
      throwsA(isA<ImportCancelled>()),
    );
    expect(await store.books(), isEmpty);
    expect(await originals.list().toList(), isEmpty);
  });
}
