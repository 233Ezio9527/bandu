// Synthetic Release-only duplicate import workload; no normal-entry dependency.
import 'dart:convert';
import 'dart:io';

import '../data/book_import.dart';
import '../data/reader_store.dart';

Future<void> runOriginalIdentityProbe({
  required ReaderStore store,
  required Directory root,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final marker = jsonDecode(
    await File('${root.path}/memory-probe-input.json').readAsString(),
  ) as Map;
  if (marker['synthetic'] != true ||
      marker['originalIdentity'] != true ||
      marker['originalIdentityCandidates'] != true ||
      marker['books'] != 1000) {
    throw StateError('Explicit owned original identity workload required');
  }
  final originals = Directory('${root.path}/originals'),
      source = File('${root.path}/originals/probe.txt');
  Future<int> identities() async =>
      (await store
              .customSelect('SELECT count(*) n FROM original_fingerprints')
              .getSingle())
          .read<int>('n');
  Future<int> books() async =>
      (await store.customSelect('SELECT count(*) n FROM books').getSingle())
          .read<int>('n');
  Future<int> files() async {
    var count = 0;
    await for (final entry in originals.list(followLinks: false)) {
      if (entry is File) count++;
    }
    return count;
  }

  Future<String> ranges() async => jsonEncode([
    for (final row
        in await store
            .customSelect(
              'SELECT book_id,start,end FROM read_ranges ORDER BY book_id,start',
            )
            .get())
      row.data,
  ]);
  Future<String> reading() async => jsonEncode(
    (await store
            .customSelect(
              'SELECT source_offset,font_size,chapter_ordinal FROM reading_state WHERE book_id=1',
            )
            .getSingle())
        .data,
  );
  final beforeFiles = await files(),
      beforeBooks = await books(),
      beforeRanges = await ranges(),
      beforeReading = await reading(),
      beforeUsage = await store.usageTotals();
  final beforeOptions =
      (await store
              .customSelect(
                'SELECT config FROM reading_options WHERE book_id=1',
              )
              .getSingle())
          .read<String>('config');
  if (beforeBooks != 1000 || beforeFiles != 1000 || await identities() != 0) {
    throw StateError('Fresh legacy library required');
  }
  final progressCounts = <int>[], retainedBooks = <int>[];
  var parserCallbacks = 0;
  final hashedLegacyRows = <int>{};
  for (var cycle = 0; cycle < 4; cycle++) {
    await sample('original-duplicate-before-$cycle');
    var indexed = 0;
    final result = await BookImportJob(store, originals).run(
      '合成大文件重复导入.txt',
      source.openRead(),
      reuseExisting: true,
      chooseEncoding: (_, _) async =>
          throw StateError('Duplicate must not reparse or ask for encoding'),
      onProgress: (_) {
        parserCallbacks++;
      },
      onIdentityProgress: (value) {
        if (value.done > indexed) indexed = value.done;
        if (value.bytesRead > 0) hashedLegacyRows.add(value.done);
      },
    );
    if (result.status != BookImportStatus.existing ||
        result.bookId != 1 ||
        result.notice.isNotEmpty) {
      throw StateError(
        'Large duplicate was not reused: ${result.status} / ${result.error} / ${result.notice}',
      );
    }
    if (await books() != beforeBooks ||
        await files() != beforeFiles ||
        await identities() != 1) {
      throw StateError('Duplicate import left another book or managed copy');
    }
    progressCounts.add(indexed);
    retainedBooks.add(result.bookId!);
    await frames(const Duration(milliseconds: 400));
    await sample('original-duplicate-after-$cycle');
  }
  if (hashedLegacyRows.length != 1 || !hashedLegacyRows.contains(0)) {
    throw StateError('Unrelated legacy originals were hashed');
  }
  final afterUsage = await store.usageTotals();
  if (parserCallbacks != 0 ||
      beforeRanges != await ranges() ||
      beforeReading != await reading() ||
      beforeUsage.attempts != afterUsage.attempts ||
      beforeUsage.reportedTokens != afterUsage.reportedTokens ||
      beforeOptions !=
          (await store
                  .customSelect(
                    'SELECT config FROM reading_options WHERE book_id=1',
                  )
                  .getSingle())
              .read<String>('config')) {
    throw StateError(
      'Duplicate check changed reading, configuration, parse data or AI usage',
    );
  }
  final fingerprint = (await store.originalFingerprint(1))!;
  if (fingerprint.name.isNotEmpty ||
      fingerprint.fingerprint.bytes != await source.length()) {
    throw StateError('Legacy name or exact byte identity changed');
  }
  await File('${root.path}/original-identity-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'cycles': 4,
      'candidateMode': true,
      'legacyHashedBooks': hashedLegacyRows.length,
      'bookIds': retainedBooks,
      'legacyRowsVisited': progressCounts,
      'fingerprints': await identities(),
      'bookCount': await books(),
      'managedFiles': await files(),
      'sourceBytes': fingerprint.fingerprint.bytes,
      'sourceSha256': fingerprint.fingerprint.sha256,
      'parserCallbacks': parserCallbacks,
      'mainReadingAndRangesPreserved': true,
      'mainOptionsAndLedgerPreserved': true,
      'realApiRequests': 0,
      'legacyFilenameNotInvented': true,
      'hashReadChunkBytes': 65536,
    }),
  );
}
