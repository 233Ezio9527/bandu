// Owned synthetic Release diagnostics; never imported by the normal entry.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/epub_source.dart';
import '../data/reader_store.dart';
import '../data/reading_options.dart';
import '../data/shelf_repository.dart';
import '../ui/continuous_reader.dart';
import '../ui/local_font_loader.dart';

class LocalFontProbePage extends StatelessWidget {
  const LocalFontProbePage({
    super.key,
    required this.store,
    required this.book,
    required this.font,
    required this.ordinal,
    required this.offset,
    required this.onPosition,
  });
  final ReaderStore store;
  final BookEntry book;
  final String font;
  final int ordinal, offset;
  final ValueChanged<int> onPosition;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('合成本地字体内存样本')),
    body: ContinuousReader(
      store: store,
      bookId: book.id,
      chapter: ChapterEntry('合成正文', '', 0, book.units),
      firstOrdinal: 0,
      lastOrdinal: book.blocks - 1,
      targetOrdinal: ordinal,
      targetOffset: offset,
      fontSize: 20,
      options: ReadingOptions(font: font),
      onSelection: (_) {},
      onPosition: onPosition,
      onError: (error) => throw StateError(error),
    ),
  );
}

Future<void> runLocalFontProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final input = jsonDecode(
    await File('${root.path}/local-font-input.json').readAsString(),
  ) as Map;
  if (input['synthetic'] != true || input['fontBytes'] != 10596336) {
    throw StateError('Explicit owned font fixture required');
  }
  final shelf = ShelfRepository(store, root),
      book = (await ShelfRepository(store, root).byId(1))!.book;
  if (book.units != 20000000 || LocalFontSession.shared.admittedBytes != 0) {
    throw StateError('Unexpected font diagnostic baseline');
  }
  final beforeOptions = jsonEncode((await shelf.reading(1)).toJson()),
      beforeUsage = await store.usageTotals();
  Future<String> ranges() async => jsonEncode([
    for (final row
        in await store
            .customSelect(
              'SELECT book_id,start,end FROM read_ranges ORDER BY book_id,start',
            )
            .get())
      row.data,
  ]);
  final beforeRanges = await ranges();
  await sample('local-font-before');
  // End this helper before sampling/reading: do not retain an artificial font
  // byte buffer throughout the four reading cycles.
  Future<LocalFontEntry> collect() async {
    final bytes = await File('${root.path}/local-font-input.ttf').readAsBytes();
    return store.importLocalFont('合成内存字体.ttf', bytes);
  }

  final entry = await collect();
  if (entry.id != 'local:${input['fontSha256']}' ||
      entry.size != input['fontBytes']) {
    throw StateError('Font fixture digest differs');
  }
  await LocalFontSession.shared.ensure(store, entry.id);
  await frames(const Duration(milliseconds: 500));
  await sample('local-font-registered');
  final positions = <int>[], targets = [0, 10000000, 19990000, 0];
  for (var cycle = 0; cycle < targets.length; cycle++) {
    await LocalFontSession.shared.ensure(store, entry.id);
    final offset = targets[cycle],
        window = await store.windowAt(book.id, targets[cycle]);
    var actual = -1;
    final base = await wait((w) => w is ContinuousReader);
    final route = Navigator.of(base).push<void>(
      MaterialPageRoute(
        builder: (_) => LocalFontProbePage(
          store: store,
          book: book,
          font: entry.id,
          ordinal: window.blocks.first.ordinal,
          offset: offset,
          onPosition: (value) {
            actual = value;
          },
        ),
      ),
    );
    final page = await wait((w) => w is LocalFontProbePage);
    await frames(const Duration(milliseconds: 1200));
    await sample('local-font-reader-open-$cycle');
    positions.add(actual);
    if (actual < 0 ||
        (actual - offset).abs() > 120 ||
        LocalFontSession.shared.admittedBytes != entry.size) {
      throw StateError('Font registration repeated or reading anchor moved');
    }
    Navigator.of(page).pop();
    await route;
    await frames(const Duration(milliseconds: 600));
    await waitForDiagnosticDisposal(
      root: Navigator.of(base).context as Element,
      matches: (w) => w is LocalFontProbePage,
      frames: frames,
    );
    await sample('local-font-reader-closed-$cycle');
  }
  if (jsonEncode((await shelf.reading(1)).toJson()) != beforeOptions ||
      await ranges() != beforeRanges ||
      (await store.usageTotals()).attempts != beforeUsage.attempts) {
    throw StateError(
      'Font probe changed book preferences, read grants or usage',
    );
  }
  await File('${root.path}/local-font-probe.json').writeAsString(
    jsonEncode({
      'verified': true,
      'synthetic': true,
      'fontId': entry.id,
      'fontBytes': entry.size,
      'admittedBytes': LocalFontSession.shared.admittedBytes,
      'positions': positions,
      'targets': targets,
      'realApiRequests': 0,
      'mainPreferencesAndReadsPreserved': true,
      'engineFontsRetainedUntilProcessExit': true,
    }),
  );
}
