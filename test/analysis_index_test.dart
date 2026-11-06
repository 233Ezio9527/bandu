import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/recall.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late int book;
  const a = '银狐在桥边等候。\n\n', b = '银狐的身份仍未知。';
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('资料索引', '/mock.txt');
    await store.addBlocks(book, [const TextBlock(0, 0, a + b)]);
    await store.setState(book, 'ready');
  });
  tearDown(() => store.close());
  Future<int> material(int start, String text, String summary) async {
    final rev = (await store.analysisOptions(book)).revision;
    final id = await store.createAnalysisJob(
      bookId: book,
      mode: 'full',
      units: (a + b).length,
      revision: rev,
      tokenLimit: 0,
      totalSegments: 2,
      focus: '',
      source: {},
      estimate: {},
    );
    String hash(String value) => sha256.convert(utf8.encode(value)).toString();
    await store.appendAnalysisSegments(id, [
      AnalysisSegmentDraft(0, 0, a.length, hash(a)),
      AnalysisSegmentDraft(1, a.length, (a + b).length, hash(b)),
    ]);
    await store.finishAnalysisPreparation(id);
    final actual =
        (await store
                .customSelect(
                  'SELECT id FROM analysis_segments WHERE job_id=? AND start=?',
                  variables: [Variable(id), Variable(start)],
                )
                .getSingle())
            .read<int>('id');
    final proof = await store.selection(book, start, start + text.length);
    final output = await store.createAnalysisOutput(
      actual,
      hash('input$start'),
      {
        'bookId': book,
        'start': start,
        'end': start + text.length,
        'text': text,
        'hidden': [
          for (final r in proof.hidden) [r.start, r.end],
        ],
      },
      {},
      {},
    );
    await store.finishAnalysisOutput(
      output,
      jsonEncode({'summary': summary, 'facts': []}),
      summary,
      [],
    );
    return output;
  }

  test('unread full-book material never enters results; historical permission never fills a gap', () async {
    final past = await material(0, a, '银狐曾在桥边等待。');
    final future = await material(a.length, b, '银狐可能隐藏身份。');
    await store.markRead(book, [SourceRange(0, a.length - 2)]);
    expect(
      await store.permitsSource(
        book,
        SourceRange(0, a.length),
        visible: const [],
        position: a.length,
        historical: false,
      ),
      true,
    );
    expect(
      await store.permitsSource(
        book,
        SourceRange(0, a.length + 1),
        visible: const [],
        position: a.length + 1,
        historical: false,
      ),
      false,
    );
    var hits = await store.searchAnalysis(
      RecallAccess(bookId: book, position: a.length, historical: false),
      '银狐',
    );
    expect(hits.map((h) => h.outputId), [past]);
    await store.markRead(book, [SourceRange(a.length, (a + b).length)]);
    hits = await store.searchAnalysis(
      RecallAccess(bookId: book, position: 0, historical: false),
      '银狐',
    );
    expect(hits, isEmpty);
    hits = await store.searchAnalysis(
      RecallAccess(bookId: book, position: 0, historical: true),
      '银狐',
    );
    expect(hits.map((h) => h.outputId).toSet(), {past, future});
    await store.clearRead(book);
    expect(
      await store.searchAnalysis(
        RecallAccess(bookId: book, position: (a + b).length, historical: true),
        '银狐',
      ),
      isEmpty,
    );
  });
  test('filter invalidation hides stale indexed output and local reindexing performs no AI work', () async {
    await material(0, a, '银狐的前文资料');
    await store.markRead(book, [SourceRange(0, a.length)]);
    final access = RecallAccess(
      bookId: book,
      position: a.length,
      historical: true,
    );
    expect(await store.searchAnalysis(access, '银狐'), hasLength(1));
    await store.clearAnalysisIndex(book);
    expect(
      (await store
              .customSelect('SELECT COUNT(*) n FROM analysis_search')
              .getSingle())
          .read<int>('n'),
      0,
    );
    expect(await store.searchAnalysis(access, '银狐'), hasLength(1));
    await store.saveTextFilters(book, [const TextFilterRule('银狐')]);
    expect(await store.searchAnalysis(access, '银狐'), isEmpty);
    expect((await store.usageTotals()).attempts, 0);
  });
  test('cancelled rebuild rolls back and permanent deletion removes FTS terms before cascades', () async {
    await material(0, a, '银狐的资料');
    await store.clearAnalysisIndex(book);
    await expectLater(
      store.ensureAnalysisIndex(book, cancelled: () => true),
      throwsStateError,
    );
    expect(
      (await store
              .customSelect('SELECT COUNT(*) n FROM analysis_search')
              .getSingle())
          .read<int>('n'),
      0,
    );
    await store.ensureAnalysisIndex(book);
    final root = await Directory.systemTemp.createTemp('bandu-material-purge-');
    try {
      final shelf = ShelfRepository(store, root);
      await shelf.trash(book, true);
      await shelf.purge(book);
      expect(
        (await store
                .customSelect('SELECT COUNT(*) n FROM analysis_search')
                .getSingle())
            .read<int>('n'),
        0,
      );
      expect(
        (await store
                .customSelect('SELECT COUNT(*) n FROM analysis_fts')
                .getSingle())
            .read<int>('n'),
        0,
      );
      expect(
        await store.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    } finally {
      await root.delete(recursive: true);
    }
  });
}
