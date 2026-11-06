part of 'reader_store.dart';

// The worker receives bounded strings/state only, never a database or widget.
List<Object?> _parseMarkdownBatch(
  List<List<Object>> blocks,
  List<Object?> state,
) {
  final parser = MarkdownPresentation.fromState(state);
  return [
    [
      for (final block in blocks)
        [
          block[0],
          encodeMarkdownIndex(
            parser.add(block[2] as String, block[1] as int),
            block[1] as int,
          ),
        ],
    ],
    parser.state,
  ];
}

Future<List<Object?>> _parseMarkdownOutsideStore(
  List<List<Object>> blocks,
  List<Object?> state,
) => Isolate.run(() => _parseMarkdownBatch(blocks, state));

List<List<Object>> _compactMarkdownBatch(List<List<Object>> rows) => [
  for (final row in rows)
    [
      row[0],
      encodeMarkdownIndex(
        decodeMarkdownIndex(
          row[3] as String,
          from: row[1] as int,
          to: (row[1] as int) + (row[2] as String).length,
        ),
        row[1] as int,
      ),
    ],
];
Future<List<List<Object>>> _compactMarkdownOutsideStore(
  List<List<Object>> rows,
) => Isolate.run(() => _compactMarkdownBatch(rows));

extension MarkdownData on ReaderStore {
  Future<void> _compactLegacyMarkdown(
    BookEntry book, {
    bool Function()? cancelled,
  }) async {
    void check() {
      if (cancelled?.call() == true ||
          _closing != null ||
          _transactionsClosed) {
        throw ImportCancelled();
      }
    }

    var after = -1, seen = 0;
    while (true) {
      check();
      final rows = await customSelect(
        '''SELECT m.ordinal,m.config,b.start,b.body FROM markdown_blocks m
        JOIN blocks b ON b.book_id=m.book_id AND b.ordinal=m.ordinal
        WHERE m.book_id=? AND m.ordinal>? ORDER BY m.ordinal LIMIT 32''',
        variables: [Variable(book.id), Variable(after)],
      ).get();
      if (rows.isEmpty) break;
      final input = [
        for (final row in rows)
          <Object>[
            row.read<int>('ordinal'),
            row.read<int>('start'),
            row.read<String>('body'),
            row.read<String>('config'),
          ],
      ];
      final converted = await _compactMarkdownOutsideStore(input);
      check();
      await transaction(() async {
        for (var i = 0; i < converted.length; i++) {
          check();
          final changed = await customUpdate(
            'UPDATE markdown_blocks SET config=? WHERE book_id=? AND ordinal=? AND config=?',
            variables: [
              Variable(converted[i][1] as String),
              Variable(book.id),
              Variable(converted[i][0] as int),
              Variable(input[i][3] as String),
            ],
          );
          if (changed != 1) {
            throw StateError('Markdown index changed during compaction');
          }
        }
      });
      seen += rows.length;
      after = rows.last.read<int>('ordinal');
    }
    check();
    final count = (await customSelect(
      'SELECT COUNT(*) n FROM markdown_blocks WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingle()).read<int>('n');
    if (seen != book.blocks || count != book.blocks) {
      throw StateError('Incomplete Markdown index; original text retained');
    }
    await customStatement(
      'UPDATE markdown_format SET version=2 WHERE book_id=? AND version=1',
      [book.id],
    );
  }

  MarkdownAssetAccess markdownAssetAccess(int bookId) =>
      _StoreMarkdownAssets(this, bookId);
  Future<ReadingWindow?> _markdownWindow(
    int bookId,
    List<TextBlock> blocks,
  ) async {
    if (blocks.isEmpty) return null;
    final format = await customSelect(
      'SELECT version FROM markdown_format WHERE book_id=?',
      variables: [Variable(bookId)],
    ).getSingleOrNull();
    if (![1, 2, 3].contains(format?.read<int>('version'))) return null;
    final rows = await customSelect(
      'SELECT ordinal,config FROM markdown_blocks WHERE book_id=? AND ordinal>=? AND ordinal<=? ORDER BY ordinal',
      variables: [
        Variable(bookId),
        Variable(blocks.first.ordinal),
        Variable(blocks.last.ordinal),
      ],
    ).get();
    if (rows.length != blocks.length) {
      throw const FormatException('Markdown 排版索引不完整，原文仍保留');
    }
    final runs = <EpubRun>[],
        syntax = <SourceRange>[],
        structures = <MarkdownBlock>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i],
          block = blocks[i],
          config = row.read<String>('config');
      if (row.read<int>('ordinal') != block.ordinal ||
          config.length > 256 * 1024) {
        throw const FormatException('Markdown 排版索引异常');
      }
      final overlay = decodeMarkdownIndex(
        config,
        from: block.start,
        to: block.end,
      );
      runs.addAll(overlay.runs);
      runs.addAll([
        for (final image in overlay.images)
          EpubRun(
            image.start,
            image.end,
            const EpubStyle(),
            image: image.target,
          ),
      ]);
      syntax.addAll(overlay.syntax);
      structures.addAll(overlay.blocks);
    }
    runs.sort((a, b) => a.start.compareTo(b.start));
    return ReadingWindow(
      bookId,
      blocks,
      presentation: runs,
      markupHidden: mergeRanges(syntax),
      markdownResources: markdownAssetAccess(bookId),
      markdownBlocks: structures,
      hidden: await filterRanges(bookId, blocks.first.start, blocks.last.end),
    );
  }

  Future<void> _createMarkdownTables() async {
    await customStatement(
      '''CREATE TABLE markdown_format(
      book_id INTEGER PRIMARY KEY REFERENCES books(id),version INTEGER NOT NULL)''',
    );
    await customStatement('''CREATE TABLE markdown_blocks(
      book_id INTEGER NOT NULL REFERENCES books(id),ordinal INTEGER NOT NULL,
      config TEXT NOT NULL,PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID''');
    await customStatement('''CREATE TABLE markdown_assets(
      book_id INTEGER NOT NULL REFERENCES books(id),target TEXT NOT NULL,
      bytes BLOB,sha256 TEXT NOT NULL,notice TEXT NOT NULL,
      PRIMARY KEY(book_id,target)) WITHOUT ROWID''');
  }

  /// Canonical text is immutable. A separate presentation index is published
  /// only when all blocks were processed. Interruption is resumed manually.
  Future<void> ensureMarkdownPresentation(
    BookEntry book, {
    Directory? resourceRoot,
    bool Function()? cancelled,
  }) async {
    await requireSourceAvailable(book.id);
    if (!book.path.toLowerCase().endsWith('.md') || book.kind != 'text') return;
    final existing = _markdownJobs[book.id];
    if (existing != null) return existing;
    final job = _indexMarkdown(
      book,
      resourceRoot: resourceRoot,
      cancelled: cancelled,
    );
    _markdownJobs[book.id] = job;
    try {
      await job;
    } finally {
      if (identical(_markdownJobs[book.id], job)) _markdownJobs.remove(book.id);
    }
  }

  Future<void> _indexMarkdown(
    BookEntry book, {
    Directory? resourceRoot,
    bool Function()? cancelled,
  }) async {
    final format = await customSelect(
      'SELECT version FROM markdown_format WHERE book_id=?',
      variables: [Variable(book.id)],
    ).getSingleOrNull();
    if (format?.read<int>('version') == 3) return;
    if (format?.read<int>('version') == 1) {
      await _compactLegacyMarkdown(book, cancelled: cancelled);
    }
    if (format != null && ![1, 2].contains(format.read<int>('version'))) {
      throw const FormatException(
        'Markdown presentation was created by an unsupported version',
      );
    }
    bool stopped() =>
        cancelled?.call() == true || _closing != null || _transactionsClosed;
    void check() {
      if (stopped()) throw ImportCancelled();
    }

    check();
    // Keep published v1/v2 overlays usable throughout a cancelled upgrade.
    // SQLite stages metadata in bounded batches, outside Dart's source buffers.
    // The connection-local TEMP table is never included in a portable backup.
    await customStatement(
      '''CREATE TEMP TABLE IF NOT EXISTS markdown_blocks_pending(
      book_id INTEGER NOT NULL,ordinal INTEGER NOT NULL,config TEXT NOT NULL,
      PRIMARY KEY(book_id,ordinal)) WITHOUT ROWID''',
    );
    await customStatement(
      'DELETE FROM markdown_blocks_pending WHERE book_id=?',
      [book.id],
    );
    try {
      final totals = await customSelect(
        'SELECT count(*) n,COALESCE(sum(length(bytes)),0) bytes FROM markdown_assets WHERE book_id=?',
        variables: [Variable(book.id)],
      ).getSingle();
      var after = -1,
          assetCount = totals.read<int>('n'),
          assetBytes = totals.read<int>('bytes');
      var state = <Object?>[null, 0, false];
      while (true) {
        check();
        final rows = await customSelect(
          'SELECT ordinal,start,body FROM blocks WHERE book_id=? AND ordinal>? ORDER BY ordinal LIMIT 32',
          variables: [Variable(book.id), Variable(after)],
        ).get();
        if (rows.isEmpty) break;
        final input = [
          for (final r in rows)
            <Object>[
              r.read<int>('ordinal'),
              r.read<int>('start'),
              r.read<String>('body'),
            ],
        ];
        final parserState = state;
        final parsed = await _parseMarkdownOutsideStore(input, parserState);
        check();
        final metadata = parsed[0] as List;
        state = (parsed[1] as List).cast<Object?>();
        for (var i = 0; i < metadata.length; i++) {
          check();
          final item = metadata[i] as List, config = item[1] as String;
          if (config.length > 256 * 1024) {
            throw const FormatException('Markdown block metadata is too large');
          }
          final block = rows[i];
          final overlay = decodeMarkdownIndex(
            config,
            from: block.read<int>('start'),
            to: block.read<int>('start') + block.read<String>('body').length,
          );
          for (final image in overlay.images) {
            final known = await customSelect(
              'SELECT 1 FROM markdown_assets WHERE book_id=? AND target=?',
              variables: [Variable(book.id), Variable(image.target)],
            ).getSingleOrNull();
            if (known != null) continue;
            if (assetCount >= 4096) continue;
            var asset = await readMarkdownAsset(
              image.target,
              resourceRoot,
              cancelled: stopped,
            );
            if (assetBytes + (asset.bytes?.length ?? 0) > 256 * 1024 * 1024) {
              asset = MarkdownAsset(
                image.target,
                notice: '本书已收录的图片超过 256 MiB，未继续收录',
              );
            }
            assetBytes += asset.bytes?.length ?? 0;
            assetCount++;
            check();
            await customStatement(
              'INSERT INTO markdown_assets VALUES(?,?,?,?,?)',
              [
                book.id,
                image.target,
                asset.bytes,
                asset.sha256Hex,
                asset.notice,
              ],
            );
          }
          await customStatement(
            'INSERT INTO markdown_blocks_pending VALUES(?,?,?)',
            [book.id, item[0], config],
          );
        }
        after = rows.last.read<int>('ordinal');
      }
      check();
      await transaction(() async {
        check();
        await customStatement('DELETE FROM markdown_blocks WHERE book_id=?', [
          book.id,
        ]);
        await customStatement(
          '''INSERT INTO markdown_blocks(book_id,ordinal,config)
        SELECT book_id,ordinal,config FROM markdown_blocks_pending WHERE book_id=?''',
          [book.id],
        );
        await customStatement(
          'INSERT OR REPLACE INTO markdown_format VALUES(?,3)',
          [book.id],
        );
      });
    } finally {
      await customStatement(
        'DELETE FROM markdown_blocks_pending WHERE book_id=?',
        [book.id],
      );
    }
  }
}

class _StoreMarkdownAssets implements MarkdownAssetAccess {
  _StoreMarkdownAssets(this.store, this.bookId);
  final ReaderStore store;
  final int bookId;
  @override
  Future<MarkdownAsset> load(String target) async {
    final size = await store
        .customSelect(
          'SELECT length(bytes) n FROM markdown_assets WHERE book_id=? AND target=?',
          variables: [Variable(bookId), Variable(target)],
        )
        .getSingleOrNull();
    if ((size?.readNullable<int>('n') ?? 0) > maxMarkdownImageBytes) {
      return MarkdownAsset(target, notice: '图片超过支持的大小，未加载');
    }
    final row = await store
        .customSelect(
          'SELECT bytes,sha256,notice FROM markdown_assets WHERE book_id=? AND target=?',
          variables: [Variable(bookId), Variable(target)],
        )
        .getSingleOrNull();
    if (row == null) return MarkdownAsset(target, notice: '图片未收录，请选择本地图片');
    final bytes = row.readNullable<Uint8List>('bytes'),
        digest = row.read<String>('sha256');
    if (bytes != null &&
        (bytes.length > maxMarkdownImageBytes ||
            sha256.convert(bytes).toString() != digest)) {
      return MarkdownAsset(target, notice: '图片校验失败，请重新选择');
    }
    return MarkdownAsset(
      target,
      bytes: bytes,
      sha256Hex: digest,
      notice: row.read<String>('notice'),
    );
  }

  @override
  Future<void> replace(
    String target,
    String filename,
    Stream<List<int>> source, {
    bool Function()? cancelled,
  }) async {
    if (target.isEmpty || target.length > 4096 || store._closing != null) {
      throw StateError('书库已关闭或图片引用无效');
    }
    final reference = await store
        .customSelect(
          '''SELECT 1 FROM markdown_assets a JOIN markdown_format f ON f.book_id=a.book_id
      WHERE a.book_id=? AND a.target=? AND f.version IN (1,2,3)''',
          variables: [Variable(bookId), Variable(target)],
        )
        .getSingleOrNull();
    if (reference == null) throw StateError('本书未收录此图片引用，未读取所选文件');
    final asset = await readMarkdownAssetStream(
      target,
      filename,
      source,
      cancelled: cancelled,
    );
    if (asset.bytes == null) throw FormatException(asset.notice);
    await store.transaction(() async {
      if (cancelled?.call() == true || store._closing != null) {
        throw StateError('图片收录已取消');
      }
      final known = await store
          .customSelect(
            'SELECT length(bytes) n FROM markdown_assets WHERE book_id=? AND target=?',
            variables: [Variable(bookId), Variable(target)],
          )
          .getSingleOrNull();
      final totals = await store
          .customSelect(
            'SELECT count(*) n,COALESCE(sum(length(bytes)),0) bytes FROM markdown_assets WHERE book_id=?',
            variables: [Variable(bookId)],
          )
          .getSingle();
      if ((known == null && totals.read<int>('n') >= 4096) ||
          totals.read<int>('bytes') -
                  (known?.readNullable<int>('n') ?? 0) +
                  asset.bytes!.length >
              256 * 1024 * 1024) {
        throw const FormatException('本书图片达到 4096 张或 256 MiB 上限');
      }
      await store.customStatement(
        'INSERT OR REPLACE INTO markdown_assets VALUES(?,?,?,?,?)',
        [bookId, target, asset.bytes, asset.sha256Hex, ''],
      );
    });
  }
}
