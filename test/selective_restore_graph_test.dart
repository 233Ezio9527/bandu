import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/core/material_evidence.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/chapter_rules.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;

const _profile = ApiProfile(
  id: 'graph-profile',
  name: '合成图谱接口',
  baseUrl: 'https://example.invalid',
  model: 'offline',
);
const _settings = CompanionSettings(profileId: 'graph-profile');
const _text = '银狐在桥边等待旅人。';
const _fact = {
  'kind': '人物',
  'name': '银狐',
  'text': '等待旅人',
  'quote': '银狐在桥边',
  'certainty': 'explicit',
};

Future<int> _import(
  ReaderStore store,
  Directory owner,
  String name,
  Stream<List<int>> data,
) async {
  final result = await BookImportJob(
    store,
    Directory('${owner.path}/originals'),
  ).run(name, data);
  expect(result.status, BookImportStatus.imported, reason: result.error);
  return result.bookId!;
}

Future<Map<String, int>> _graph(
  ReaderStore store,
  Directory owner,
  String label,
) async {
  final book = await _import(
    store,
    owner,
    '相同图谱书.txt',
    Stream.value(utf8.encode(_text)),
  );
  final ids = <String, int>{'book': book};
  final ai = AiRepository(store), notes = IdeaRepository(store);
  await ai.saveProfile(_profile);
  await ai.saveSettings(book, _settings);
  final source = await store.selection(book, 0, _text.length);
  final hash = sha256.convert(utf8.encode(_text)).toString();
  final proof = {
    'bookId': book,
    'start': 0,
    'end': _text.length,
    'text': _text,
    'hidden': <List<int>>[],
  };
  for (var i = 1; i <= 2; i++) {
    final job = ids['job$i'] = await store.createAnalysisJob(
      bookId: book,
      mode: 'full',
      units: _text.length,
      revision: 0,
      tokenLimit: 0,
      totalSegments: 1,
      focus: '$label-job-$i',
      source: {
        'filterVersion': (await store.filterPolicy(book)).version,
        'literalNumbers': [1, 2, 3],
      },
      estimate: {
        'bookId': book,
        'profileId': _profile.id,
        'input': {'low': 1, 'high': 2},
      },
    );
    await store.appendAnalysisSegments(job, [
      AnalysisSegmentDraft(0, 0, _text.length, hash),
    ]);
    await store.finishAnalysisPreparation(job);
    final segment = ids['segment$i'] = (await store.nextAnalysisSegment(
      job,
      full: true,
    ))!.id;
    final output = ids['output$i'] = await store.createAnalysisOutput(
      segment,
      hash,
      proof,
      _profile.requestIdentity(),
      {'focus': 'literal id:1; numbers 1,2,3'},
    );
    if (i == 1) {
      await store.finishAnalysisOutput(
        output,
        '$label-immutable-analysis',
        '$label-分析摘要',
        [_fact],
      );
    } else {
      expect(await store.reuseAnalysisOutput(output, hash), true);
    }
  }
  final report = ids['report'] = await store.customInsert(
    "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(?,0,'opaque-dependency',?,?,'preparing','synthetic','synthetic')",
    variables: [
      Variable(book),
      Variable(jsonEncode(_settings.toJson())),
      Variable('$label-report'),
    ],
  );
  final leaf = ids['leaf'] = await store.appendReportNode(
    report,
    0,
    0,
    outputs: [ids['output1']!],
  );
  final sibling = ids['sibling'] = await store.appendReportNode(
    report,
    0,
    1,
    outputs: [ids['output2']!],
  );
  final parent = ids['parent'] = await store.appendReportNode(
    report,
    1,
    0,
    children: [leaf, sibling],
  );
  final root = ids['root'] = await store.appendReportNode(
    report,
    2,
    0,
    children: [parent],
  );
  for (final node in [leaf, sibling, parent, root]) {
    ids['version$node'] = await store.customInsert(
      "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,?,'synthetic','synthetic')",
      variables: [
        Variable(node),
        Variable('$label-report-node-$node'),
        Variable(
          jsonEncode({
            'brief': '$label-report-brief',
            'literalNumbers': [1, 2, 3],
          }),
        ),
        Variable(jsonEncode(_profile.toJson())),
      ],
    );
    await store.customStatement(
      "UPDATE report_nodes SET status='complete' WHERE id=?",
      [node],
    );
  }
  await store.customStatement(
    "UPDATE reports SET prepared=1,status='complete' WHERE id=?",
    [report],
  );
  final origin = await ai.create(source, _profile, _settings);
  ids['origin'] = origin.id;
  await ai.save(
    origin.update(content: '$label-root-generated', status: 'complete'),
  );
  final reply = await ai.create(
    source,
    _profile,
    _settings,
    replyTo: origin.id,
    question: '$label-reader-question',
  );
  ids['reply'] = reply.id;
  final material = MaterialEvidence.checked(
    ids['output2']!,
    source,
    '$label-材料',
    [_fact],
  );
  await ai.save(
    reply.update(
      content: '$label-reply-generated',
      status: 'complete',
      contextIds: [origin.id],
      recallSources: [source],
      materials: [material],
      recallSearched: true,
      recallQuery: '数字 1/2/3 保持原样',
    ),
  );
  final revised = await ai.create(
    source,
    _profile,
    _settings,
    parentId: reply.id,
  );
  ids['revised'] = revised.id;
  await ai.save(
    revised.update(
      content: '$label-revised-generated',
      status: 'complete',
      contextIds: [origin.id, reply.id],
      recallSources: [source],
      materials: [material],
      recallSearched: true,
    ),
  );
  await ai.saveDraft(origin.topic, '$label-未发送追问草稿');
  final note = await notes.add(
    book,
    '$label-原始个人想法',
    ['个人'],
    explanationId: origin.id,
    excerpt: '$label-保存的生成摘录',
  );
  ids['note'] = note.id;
  await notes.edit(
    note.id,
    title: '$label-个人标题',
    body: '$label-修改后的个人想法',
    tags: ['个人'],
  );
  await notes.saveDraft(
    'new:$book:${origin.id}',
    jsonEncode({
      'title': '',
      'body': '$label-未完成点子',
      'tags': '',
      'context': {
        'explanation': origin.id,
        'excerpt': '$label-保存的生成摘录',
        'attachments': [],
      },
    }),
  );
  final cleanup = GeneratedCleanup(store);
  final preview = await CleanupReferenceScanner(cleanup).scan([
    await cleanup.inspect(book, 'explanation', origin.id),
    await cleanup.inspect(book, 'analysis_output', ids['output1']!),
  ]);
  await GeneratedCleanupCommitter(
    cleanup,
    available: () => true,
  ).commit(preview);
  return ids;
}

Future<void> _assertGraph(
  ReaderStore store,
  int book,
  String label,
  Map<String, int> original, {
  required bool remapped,
}) async {
  final jobs = await store
      .customSelect(
        'SELECT * FROM analysis_jobs WHERE book_id=? ORDER BY id',
        variables: [Variable(book)],
      )
      .get();
  expect(jobs, hasLength(2));
  final profile = (await AiRepository(store).settings(book)).profileId;
  if (remapped) expect(profile, isNot(_profile.id));
  for (final job in jobs) {
    final estimate = jsonDecode(job.read<String>('estimate_json')) as Map;
    expect(estimate['bookId'], book);
    expect(estimate['profileId'], profile);
    expect(estimate['input'], {'low': 1, 'high': 2});
    expect(jsonDecode(job.read<String>('source_json'))['literalNumbers'], [
      1,
      2,
      3,
    ]);
  }
  final rows = await store
      .customSelect(
        '''SELECT o.*,s.job_id FROM analysis_outputs o
    JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id
    WHERE j.book_id=? ORDER BY o.id''',
        variables: [Variable(book)],
      )
      .get();
  expect(rows, hasLength(2));
  final removedOutput = rows.first.read<int>('id'),
      reusedOutput = rows.last.read<int>('id');
  expect(rows.last.read<int>('reused_from'), removedOutput);
  expect(rows.first.read<String>('content'), isEmpty);
  expect(rows.last.read<String>('content'), '$label-immutable-analysis');
  final proof = jsonDecode(rows.last.read<String>('source_json')) as Map;
  expect(proof, {
    'bookId': book,
    'start': 0,
    'end': _text.length,
    'text': _text,
    'hidden': [],
  });
  expect(jsonDecode(rows.last.read<String>('settings_json')), {
    'focus': 'literal id:1; numbers 1,2,3',
  });
  expect(jsonDecode(rows.last.read<String>('profile_json'))['id'], profile);
  expect(await store.generatedRemoved('analysis_output', removedOutput), true);
  expect(
    (await store
            .customSelect(
              'SELECT * FROM analysis_facts WHERE output_id=?',
              variables: [Variable(reusedOutput)],
            )
            .get())
        .single
        .read<String>('quote'),
    _fact['quote'],
  );
  final report =
      (await store
              .customSelect(
                'SELECT * FROM reports WHERE book_id=?',
                variables: [Variable(book)],
              )
              .get())
          .single;
  expect(report.read<String>('dependency'), 'opaque-dependency');
  expect(
    jsonDecode(report.read<String>('settings_json'))['profileId'],
    profile,
  );
  final reportId = report.read<int>('id');
  final nodes = await store
      .customSelect(
        'SELECT * FROM report_nodes WHERE report_id=? ORDER BY level,ordinal',
        variables: [Variable(reportId)],
      )
      .get();
  expect(nodes, hasLength(4));
  final leaf = nodes[0].read<int>('id'),
      sibling = nodes[1].read<int>('id'),
      parent = nodes[2].read<int>('id'),
      root = nodes[3].read<int>('id');
  final inputs = await store
      .customSelect(
        'SELECT i.* FROM report_inputs i JOIN report_nodes n ON n.id=i.node_id WHERE n.report_id=? ORDER BY n.ordinal',
        variables: [Variable(reportId)],
      )
      .get();
  expect(
    inputs.map(
      (r) => [
        r.read<int>('node_id'),
        r.read<int>('ordinal'),
        r.read<int>('output_id'),
      ],
    ),
    [
      [leaf, 0, removedOutput],
      [sibling, 0, reusedOutput],
    ],
  );
  final edges = await store
      .customSelect(
        'SELECT e.* FROM report_edges e JOIN report_nodes n ON n.id=e.parent_id WHERE n.report_id=? ORDER BY n.level,e.ordinal',
        variables: [Variable(reportId)],
      )
      .get();
  expect(
    edges.map(
      (r) => [
        r.read<int>('parent_id'),
        r.read<int>('ordinal'),
        r.read<int>('child_id'),
      ],
    ),
    [
      [parent, 0, leaf],
      [parent, 1, sibling],
      [root, 0, parent],
    ],
  );
  final versions = await store
      .customSelect(
        'SELECT v.* FROM report_versions v JOIN report_nodes n ON n.id=v.node_id WHERE n.report_id=? ORDER BY v.id',
        variables: [Variable(reportId)],
      )
      .get();
  expect(versions, hasLength(4));
  expect(versions.map((r) => r.read<int>('node_id')).toSet(), {
    leaf,
    sibling,
    parent,
    root,
  });
  for (final version in versions) {
    expect(jsonDecode(version.read<String>('parsed_json'))['literalNumbers'], [
      1,
      2,
      3,
    ]);
    expect(jsonDecode(version.read<String>('profile_json'))['id'], profile);
  }
  final explanations = await store
      .customSelect(
        'SELECT * FROM ai_explanations WHERE book_id=? ORDER BY id',
        variables: [Variable(book)],
      )
      .get();
  expect(explanations, hasLength(3));
  final origin = explanations[0].read<int>('id'),
      reply = explanations[1].read<int>('id'),
      revised = explanations[2].read<int>('id');
  expect(explanations[0].read<String>('content'), isEmpty);
  expect(explanations[1].read<int>('reply_to'), origin);
  expect(explanations[2].read<int>('parent_id'), reply);
  expect(explanations[2].read<int>('reply_to'), origin);
  expect(explanations.map((r) => r.read<int>('topic_id')).toSet(), {origin});
  final context = jsonDecode(explanations[1].read<String>('context')) as Map;
  expect(context['ids'], [origin]);
  expect(context['recallSources'], [
    {'b': book, 'a': 0, 'z': _text.length, 't': _text},
  ]);
  expect(context['materials'].single['id'], reusedOutput);
  expect(context['materials'].single['ref'], 0);
  expect(context['recallQuery'], '数字 1/2/3 保持原样');
  final decoded = (await AiRepository(store).byId(reply))!;
  expect(decoded.materials.single.outputId, reusedOutput);
  expect(decoded.materials.single.source.bookId, book);
  expect(decoded.materials.single.facts.single['quote'], _fact['quote']);
  expect(await AiRepository(store).draft(origin), '$label-未发送追问草稿');
  expect(await store.generatedRemoved('explanation', origin), true);
  final note =
      (await store
              .customSelect(
                'SELECT * FROM ideas WHERE book_id=?',
                variables: [Variable(book)],
              )
              .get())
          .single;
  expect(note.read<String>('body'), '$label-修改后的个人想法');
  expect(note.read<String>('excerpt'), '$label-保存的生成摘录');
  expect(note.read<int>('explanation_id'), origin);
  final revision = (await IdeaRepository(store).revisions(note.read<int>('id')))
      .single;
  expect(jsonDecode(revision['context']! as String)['explanation'], origin);
  final draft =
      jsonDecode(await IdeaRepository(store).draft('new:$book:$origin')) as Map;
  expect(draft['body'], '$label-未完成点子');
  expect(draft['context']['explanation'], origin);
  expect((await store.selection(book, 0, _text.length)).text, _text);
  expect((await store.usageTotals(bookId: book)).attempts, 0);
  expect(await store.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  if (remapped) {
    for (final pair in {
      'book': book,
      'job1': jobs.first.read<int>('id'),
      'segment1': rows.first.read<int>('segment_id'),
      'output1': removedOutput,
      'report': reportId,
      'leaf': leaf,
      'origin': origin,
      'reply': reply,
      'revised': revised,
      'note': note.read<int>('id'),
    }.entries) {
      expect(pair.value, isNot(original[pair.key]), reason: pair.key);
    }
  }
  await expectLater(
    store.customStatement('UPDATE ai_explanations SET content=? WHERE id=?', [
      '迟到正文',
      origin,
    ]),
    throwsA(predicate<Object>((e) => e.toString().contains('迟到写入'))),
  );
}

void main() {
  late Directory fixtureRoot, localRoot, incomingRoot;
  late ReaderStore local, incoming;
  setUp(() async {
    fixtureRoot = await Directory.systemTemp.createTemp(
      'bandu-selective-graph-',
    );
    localRoot = await Directory('${fixtureRoot.path}/local').create();
    incomingRoot = await Directory('${fixtureRoot.path}/incoming').create();
    local = ReaderStore(File('${localRoot.path}/reader.sqlite'));
    incoming = ReaderStore(File('${incomingRoot.path}/reader.sqlite'));
  });
  tearDown(() async {
    await local.close();
    await incoming.close();
    if (!fixtureRoot.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-selective-graph-')) {
      throw StateError('Unexpected fixture');
    }
    await fixtureRoot.delete(recursive: true);
  });

  Future<BackupPreview> merge(int sourceBook) async {
    final archive = await LibraryBackup(
      incoming,
      incomingRoot,
      incomingRoot,
    ).create(Directory('${incomingRoot.path}/export'));
    final backup = await LibraryBackup(
      local,
      localRoot,
      localRoot,
    ).inspect(archive);
    final service = SelectiveRestore(local, localRoot, localRoot);
    final review = await service.review(backup, [
      RestoreDecision(
        familyId: (await incoming.bookVersion(sourceBook)).familyId,
        action: RestoreAction.copy,
      ),
    ]);
    expect(review.blockers, isEmpty);
    return service.prepare(backup, review);
  }

  Future<BackupPreview> roundTrip(ReaderStore store, Directory root) async {
    final service = LibraryBackup(store, root, localRoot);
    return service.inspect(
      await service.create(Directory('${root.path}/export-roundtrip')),
    );
  }

  test('real copy merge preserves analysis/reuse/report/material graphs, removals and personal branches through full backup', () async {
    final localIds = await _graph(local, localRoot, 'local');
    final incomingIds = await _graph(incoming, incomingRoot, 'incoming');
    expect(
      incomingIds,
      localIds,
      reason: 'Every persisted graph begins with colliding identities',
    );
    final merged = await merge(incomingIds['book']!);
    final store = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final newBook = (await store.books())
          .map((b) => b.id)
          .reduce((a, b) => a > b ? a : b);
      await _assertGraph(
        store,
        localIds['book']!,
        'local',
        localIds,
        remapped: false,
      );
      await _assertGraph(
        store,
        newBook,
        'incoming',
        incomingIds,
        remapped: true,
      );
      final saved = await roundTrip(store, Directory(merged.directory));
      final recovered = ReaderStore(File('${saved.directory}/reader.sqlite'));
      try {
        await _assertGraph(
          recovered,
          newBook,
          'incoming',
          incomingIds,
          remapped: true,
        );
        await _assertGraph(
          recovered,
          localIds['book']!,
          'local',
          localIds,
          remapped: false,
        );
      } finally {
        await recovered.close();
      }
      expect((await activeLibrary(localRoot)).path, localRoot.path);
    } finally {
      await store.close();
    }
    await _assertGraph(
      local,
      localIds['book']!,
      'local',
      localIds,
      remapped: false,
    );
  });

  test('real EPUB copy maps global document/link/run identities while retaining navigation coordinates and portable chapter undo', () async {
    const navigation =
        '<html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><span>部分</span><ol><li><a href="Text/第0.xhtml#fox">银狐</a></li><li><a href="Text/第1.xhtml#note">注释</a></li></ol></li></ol></nav></body></html>';
    Future<int> epub(ReaderStore store, Directory root) async {
      final file = await fixture(
        root,
        documents: [
          '<h1>开端</h1><p id="fox">银狐<a href="第1.xhtml#note" role="doc-noteref">1</a>经过桥边。</p>',
          '<h1>注释</h1><aside id="note"><p>这是注释。<a href="第0.xhtml#fox">返回</a></p></aside>',
        ],
        manifestExtra: '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
        assets: {'OEBPS/nav.xhtml': utf8.encode(navigation)},
      );
      final id = await _import(store, root, '同名导航.epub', file.openRead());
      final book = (await store.books()).single;
      await store.saveQuote(await store.selection(id, 0, 2));
      await store.mergeChapterWithNext(book, (await store.chapters(id)).first);
      expect(await store.hasChapterUndo(id), true);
      return id;
    }

    final localBook = await epub(local, localRoot),
        sourceBook = await epub(incoming, incomingRoot);
    expect(sourceBook, localBook);
    Future<List<Map<String, Object?>>> select(
      ReaderStore store,
      String sql,
      int book,
    ) async =>
        (await store.customSelect(sql, variables: [Variable(book)]).get())
            .map((row) => row.data)
            .toList();
    const normalized = {
      'anchors': 'SELECT d.path,a.fragment,a.start FROM epub_anchors a JOIN epub_documents d ON d.id=a.document_id WHERE a.book_id=? ORDER BY d.path,a.fragment',
      'links': 'SELECT s.path source,t.path target,l.start,l.end,l.fragment,l.noteref FROM epub_links l JOIN epub_documents s ON s.id=l.source_document_id JOIN epub_documents t ON t.id=l.target_document_id WHERE l.book_id=? ORDER BY s.path,l.start,l.id',
      'navigation': 'SELECT n.ordinal,n.parent,n.depth,n.title,d.path,n.fragment FROM epub_navigation n LEFT JOIN epub_documents d ON d.id=n.document_id WHERE n.book_id=? ORDER BY n.ordinal',
      'chapters': 'SELECT ordinal,title,path,start,end FROM chapters WHERE book_id=? ORDER BY ordinal',
      'undo': 'SELECT ordinal,title,path,start,end FROM chapter_undo WHERE book_id=? ORDER BY ordinal',
      'membership': 'SELECT chapter_ordinal,document FROM epub_chapter_documents WHERE book_id=? ORDER BY chapter_ordinal,document',
      'undoMembership': 'SELECT chapter_ordinal,document FROM epub_chapter_documents_undo WHERE book_id=? ORDER BY chapter_ordinal,document',
    };
    final expected = {
      for (final item in normalized.entries)
        item.key: await select(incoming, item.value, sourceBook),
    };
    expect(expected['navigation'], hasLength(3));
    expect(expected['links'], hasLength(2));
    final merged = await merge(sourceBook);
    final restored = ReaderStore(File('${merged.directory}/reader.sqlite'));
    try {
      final book = (await restored.books()).singleWhere(
        (entry) => entry.id != localBook,
      );
      expect(book.id, isNot(sourceBook));
      for (final item in normalized.entries) {
        expect(
          await select(restored, item.value, book.id),
          expected[item.key],
          reason: item.key,
        );
      }
      for (final table in ['epub_documents', 'epub_links', 'epub_runs']) {
        final oldIds = await select(
          incoming,
          'SELECT id FROM $table WHERE book_id=? ORDER BY id',
          sourceBook,
        );
        final newIds = await select(
          restored,
          'SELECT id FROM $table WHERE book_id=? ORDER BY id',
          book.id,
        );
        expect(newIds, hasLength(oldIds.length));
        expect(
          newIds
              .map((r) => r['id'])
              .toSet()
              .intersection(oldIds.map((r) => r['id']).toSet()),
          isEmpty,
          reason: table,
        );
      }
      expect(
        (await restored
                .customSelect(
                  'SELECT source_path FROM chapter_undo_meta WHERE book_id=?',
                  variables: [Variable(book.id)],
                )
                .getSingle())
            .read<String>('source_path'),
        book.path,
      );
      final offset = await restored.resolveEpubTarget(
        book.id,
        const EpubTarget('OEBPS/Text/第1.xhtml', 'note'),
      );
      expect(offset, isNotNull);
      final saved = await roundTrip(restored, Directory(merged.directory));
      final recovered = ReaderStore(File('${saved.directory}/reader.sqlite'));
      try {
        final recoveredBook = (await recovered.books()).singleWhere(
          (b) => b.id == book.id,
        );
        expect(await recovered.undoChapterPreview(recoveredBook), true);
        expect((await recovered.chapters(book.id)), hasLength(2));
        expect(
          (await recovered.quotes(book.id)).single.text,
          (await incoming.quotes(sourceBook)).single.text,
        );
        expect(
          await recovered.resolveEpubTarget(
            book.id,
            const EpubTarget('OEBPS/Text/第1.xhtml', 'note'),
          ),
          offset,
        );
        expect(
          await recovered.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
      } finally {
        await recovered.close();
      }
      expect((await local.chapters(localBook)), hasLength(1));
      expect(await local.hasChapterUndo(localBook), true);
    } finally {
      await restored.close();
    }
  });
}
