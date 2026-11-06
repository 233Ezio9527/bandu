part of 'reader_store.dart';

extension AnalysisIndex on ReaderStore {
  Future<void> _createAnalysisIndex() async {
    await customStatement('''CREATE TABLE analysis_search (
      output_id INTEGER PRIMARY KEY REFERENCES analysis_outputs(id) ON DELETE CASCADE,
      book_id INTEGER NOT NULL REFERENCES books(id),tokens TEXT NOT NULL)''');
    await customStatement(
      'CREATE INDEX analysis_search_book ON analysis_search(book_id,output_id)',
    );
    await customStatement(
      "CREATE VIRTUAL TABLE analysis_fts USING fts5(book_key,tokens,content='')",
    );
    await customStatement(
      '''CREATE TABLE analysis_search_state (
      book_id INTEGER PRIMARY KEY REFERENCES books(id),after_id INTEGER NOT NULL DEFAULT 0)''',
    );
    await customStatement(
      'CREATE INDEX analysis_output_segment ON analysis_outputs(segment_id,id)',
    );
  }

  Future<void> _indexAnalysisOutput(int id) async {
    if (await customSelect(
          'SELECT 1 FROM analysis_search WHERE output_id=?',
          variables: [Variable(id)],
        ).getSingleOrNull() !=
        null) {
      return;
    }
    final row = await customSelect(
      '''SELECT o.summary,j.book_id FROM analysis_outputs o
      JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id
      WHERE o.id=? AND o.status='complete' AND length(o.summary)<=300''',
      variables: [Variable(id)],
    ).getSingleOrNull();
    if (row == null) return;
    final facts = await customSelect(
      'SELECT kind,name,body FROM analysis_facts WHERE output_id=? ORDER BY ordinal LIMIT 8',
      variables: [Variable(id)],
    ).get();
    final text = StringBuffer(row.read<String>('summary'));
    for (final fact in facts) {
      final name = fact.read<String>('name'), body = fact.read<String>('body');
      if (name.length > 40 || body.length > 100) {
        throw StateError('解析资料字段超限，未建立索引');
      }
      text.write(' ${fact.read<String>('kind')} $name $body');
    }
    final tokens = recallTerms(text.toString(), limit: 2048).join(' ');
    await customStatement('INSERT INTO analysis_search VALUES(?,?,?)', [
      id,
      row.read<int>('book_id'),
      tokens,
    ]);
    await customStatement(
      'INSERT INTO analysis_fts(rowid,book_key,tokens) VALUES(?,?,?)',
      [id, 'b${row.read<int>('book_id')}', tokens],
    );
  }

  /// Upgrade old complete outputs in bounded batches. Rebuilding this local
  /// index never calls AI, changes read permissions, or reparses the novel.
  Future<void> ensureAnalysisIndex(
    int bookId, {
    bool Function()? cancelled,
  }) async {
    while (true) {
      if (cancelled?.call() == true) throw StateError('资料检索已暂停');
      var done = false;
      await transaction(() async {
        final cursor =
            (await customSelect(
              'SELECT after_id FROM analysis_search_state WHERE book_id=?',
              variables: [Variable(bookId)],
            ).getSingleOrNull())?.read<int>('after_id') ??
            0;
        final rows = await customSelect(
          '''SELECT o.id FROM analysis_outputs o
          JOIN analysis_segments s ON s.id=o.segment_id JOIN analysis_jobs j ON j.id=s.job_id
          WHERE j.book_id=? AND o.id>? AND o.status='complete' ORDER BY o.id LIMIT 64''',
          variables: [Variable(bookId), Variable(cursor)],
        ).get();
        if (rows.isEmpty) {
          done = true;
          return;
        }
        for (final row in rows) {
          if (cancelled?.call() == true) throw StateError('资料检索已暂停');
          await _indexAnalysisOutput(row.read<int>('id'));
        }
        await customStatement(
          'INSERT INTO analysis_search_state VALUES(?,?) ON CONFLICT(book_id) DO UPDATE SET after_id=excluded.after_id',
          [bookId, rows.last.read<int>('id')],
        );
      });
      if (done) return;
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> removeAnalysisOutputIndex(int outputId) async {
    final row = await customSelect(
      '''SELECT book_id,
      CASE WHEN octet_length(tokens)<=1024000 THEN tokens ELSE NULL END tokens
      FROM analysis_search WHERE output_id=?''',
      variables: [Variable(outputId)],
    ).getSingleOrNull();
    if (row == null) return;
    final tokens = row.readNullable<String>('tokens');
    if (tokens == null) throw StateError('解析检索缓存异常，未清理成果');
    await customStatement(
      "INSERT INTO analysis_fts(analysis_fts,rowid,book_key,tokens) VALUES('delete',?,?,?)",
      [outputId, 'b${row.read<int>('book_id')}', tokens],
    );
    await customStatement('DELETE FROM analysis_search WHERE output_id=?', [
      outputId,
    ]);
  }

  Future<void> clearAnalysisIndex(int bookId) async {
    while (true) {
      final rows = await customSelect(
        'SELECT output_id,tokens FROM analysis_search WHERE book_id=? ORDER BY output_id LIMIT 64',
        variables: [Variable(bookId)],
      ).get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        await customStatement(
          "INSERT INTO analysis_fts(analysis_fts,rowid,book_key,tokens) VALUES('delete',?,?,?)",
          [row.read<int>('output_id'), 'b$bookId', row.read<String>('tokens')],
        );
        await customStatement('DELETE FROM analysis_search WHERE output_id=?', [
          row.read<int>('output_id'),
        ]);
      }
    }
    await customStatement('DELETE FROM analysis_search_state WHERE book_id=?', [
      bookId,
    ]);
  }

  Future<List<MaterialEvidence>> searchAnalysis(
    RecallAccess access,
    String query, {
    bool Function()? cancelled,
    int limit = 24,
  }) async {
    final terms = recallTerms(query, limit: 24);
    if (terms.isEmpty) return [];
    await ensureAnalysisIndex(access.bookId, cancelled: cancelled);
    final revision = (await analysisOptions(access.bookId)).revision,
        policy = await filterPolicy(access.bookId);
    final rows = await customSelect(
      '''SELECT o.id,o.source_json,o.summary FROM analysis_fts
      JOIN analysis_search i ON i.output_id=analysis_fts.rowid
      JOIN analysis_outputs o ON o.id=i.output_id JOIN analysis_segments s ON s.id=o.segment_id
      JOIN analysis_jobs j ON j.id=s.job_id
      WHERE analysis_fts MATCH ? AND i.book_id=? AND j.revision=? AND j.status<>'stale'
      AND o.status='complete' ${access.historical ? '' : 'AND s.end<=?'}
      AND EXISTS(SELECT 1 FROM read_ranges r WHERE r.book_id=i.book_id AND r.start<s.end AND r.end>s.start)
      ORDER BY bm25(analysis_fts,0.0,1.0),o.id DESC LIMIT ?''',
      variables: [
        Variable(
          'book_key:"b${access.bookId}" AND tokens:(${terms.map((t) => '"${t.replaceAll('"', '""')}"').join(' OR ')})',
        ),
        Variable(access.bookId),
        Variable(revision),
        if (!access.historical) Variable(access.position),
        Variable(limit.clamp(1, 24)),
      ],
    ).get();
    final result = <MaterialEvidence>[];
    for (final row in rows) {
      if (cancelled?.call() == true) throw StateError('资料检索已暂停');
      final id = row.read<int>('id'), summary = row.read<String>('summary');
      final proof = _analysisProof(
        jsonDecode(row.read<String>('source_json')) as Map<String, dynamic>,
      );
      final canonical = await selection(access.bookId, proof.start, proof.end);
      if (proof.bookId != access.bookId ||
          canonical.text != proof.text ||
          canonical.displayText != proof.displayText) {
        continue;
      }
      if ((await imageRanges(
        access.bookId,
        proof.start,
        proof.end,
      )).isNotEmpty) {
        continue;
      }
      final read = await readRanges(access.bookId, proof.start, proof.end);
      final allowed = [
        ...read
            .where((r) => access.historical || r.start < access.position)
            .map(
              (r) => SourceRange(
                r.start,
                access.historical ? r.end : r.end.clamp(0, access.position),
              ),
            ),
        ...canonical.hidden,
        for (final match in RegExp(r'\s+').allMatches(canonical.text))
          SourceRange(
            canonical.start + match.start,
            canonical.start + match.end,
          ),
      ];
      if (!coversRange(allowed, SourceRange(proof.start, proof.end))) continue;
      final facts = await customSelect(
        'SELECT kind,name,body,quote,inferred FROM analysis_facts WHERE output_id=? ORDER BY ordinal LIMIT 8',
        variables: [Variable(id)],
      ).get();
      result.add(
        MaterialEvidence.checked(id, canonical, summary, [
          for (final fact in facts)
            {
              'kind': fact.read<String>('kind'),
              'name': fact.read<String>('name'),
              'text': fact.read<String>('body'),
              'quote': fact.read<String>('quote'),
              'certainty': fact.read<int>('inferred') == 1
                  ? 'inference'
                  : 'explicit',
            },
        ]),
      );
    }
    if (cancelled?.call() == true ||
        (await analysisOptions(access.bookId)).revision != revision ||
        (await filterPolicy(access.bookId)).version != policy.version) {
      throw StateError('资料依据已变化，请重新检索');
    }
    return result;
  }
}
