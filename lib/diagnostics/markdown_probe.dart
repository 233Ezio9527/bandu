// Owned synthetic diagnostics only. The normal reader never imports this.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../ai/repository.dart';
import '../core/epub_source.dart';
import '../data/book_import.dart';
import '../data/reader_store.dart';
import '../ui/continuous_reader.dart';
import '../ui/epub_surface.dart';
import '../ui/markdown_image.dart';

class MarkdownProbePage extends StatelessWidget {
  const MarkdownProbePage({
    super.key,
    required this.store,
    required this.book,
    required this.ordinal,
    required this.offset,
    required this.onPosition,
  });
  final ReaderStore store;
  final BookEntry book;
  final int ordinal, offset;
  final ValueChanged<int> onPosition;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('合成 Markdown 内存样本')),
    body: ContinuousReader(
      store: store,
      bookId: book.id,
      chapter: ChapterEntry('合成正文', '', 0, book.units),
      firstOrdinal: 0,
      lastOrdinal: book.blocks - 1,
      targetOrdinal: ordinal,
      targetOffset: offset,
      fontSize: 20,
      onSelection: (_) {},
      onPosition: onPosition,
      onError: (error) => throw StateError(error),
    ),
  );
}

Future<void> runMarkdownProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final input = jsonDecode(
    await File('${root.path}/markdown-input.json').readAsString(),
  ) as Map;
  if (input['synthetic'] != true || input['sourceUnits'] != 20000000) {
    throw StateError('Explicit owned Markdown fixture required');
  }
  final beforeUsage = await store.usageTotals(),
      beforeSettings = jsonEncode(
        (await AiRepository(store).settings(1)).toJson(),
      );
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
  final scratchRoot = Directory('${root.path}/markdown-scratch');
  if (await scratchRoot.exists()) {
    throw StateError('Fresh Markdown scratch required');
  }
  await scratchRoot.create();
  final scratch = ReaderStore(File('${scratchRoot.path}/reader.sqlite')),
      positions = <int>[],
      cacheOpen = <int>[],
      cacheClosed = <int>[];
  final cache = PaintingBinding.instance.imageCache,
      cacheBefore = PaintingBinding.instance.imageCache.currentSizeBytes;
  await sample('markdown-import-before');
  try {
    final original = File('${root.path}/markdown-input/source.md');
    final result =
        await BookImportJob(
          scratch,
          Directory('${scratchRoot.path}/originals'),
        ).run(
          'memory.md',
          original.openRead(),
          markdownDirectory: Directory('${root.path}/markdown-input'),
        );
    if (result.status != BookImportStatus.imported) {
      throw StateError('Markdown import failed: ${result.error}');
    }
    final book = (await scratch.books()).single;
    if (book.units != 20000000 || book.blocks < 4000) {
      throw StateError('Large Markdown fixture was not fully indexed');
    }
    await sample('markdown-import-complete');
    final targets = [0, 10000000, 19990000, 0];
    for (var cycle = 0; cycle < targets.length; cycle++) {
      final offset = targets[cycle],
          window = await scratch.windowAt(book.id, targets[cycle]);
      final base = await wait((w) => w is ContinuousReader),
          navigator = Navigator.of(base);
      var latest = offset;
      final closed = navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => MarkdownProbePage(
            store: scratch,
            book: book,
            ordinal: window.firstOrdinal,
            offset: offset,
            onPosition: (at) => latest = at,
          ),
        ),
      );
      final page = await wait((w) => w is MarkdownProbePage);
      await wait(
        (w) =>
            w is EpubSurface &&
            w.window.markdownResources != null &&
            w.window.start <= offset &&
            w.window.start + w.window.text.length > offset,
      );
      if (offset == 0) {
        await wait((w) => w is IconButton && w.tooltip == '更换图片');
      }
      await frames(const Duration(milliseconds: 350));
      await sample('markdown-reader-open-$cycle');
      positions.add(latest);
      cacheOpen.add(cache.currentSizeBytes);
      if ((latest - offset).abs() > 120) {
        throw StateError(
          'Markdown target restoration drifted: $latest / $offset',
        );
      }
      Navigator.of(page).pop();
      await closed;
      await frames(const Duration(milliseconds: 450));
      var pages = 0, images = 0;
      void count(Element element) {
        if (element.widget is MarkdownProbePage) pages++;
        if (element.widget is MarkdownImage) images++;
        element.visitChildren(count);
      }

      await waitForDiagnosticDisposal(
        root: navigator.context as Element,
        matches: (w) => w is MarkdownProbePage || w is MarkdownImage,
        frames: frames,
        extraSettled: () => cache.currentSizeBytes <= cacheBefore,
      );
      count(navigator.context as Element);
      if (pages != 0 || images != 0 || cache.currentSizeBytes > cacheBefore) {
        throw StateError(
          'Markdown page, image or encoded-image cache remains retained',
        );
      }
      cacheClosed.add(cache.currentSizeBytes);
      await sample('markdown-reader-closed-$cycle');
    }
    final afterUsage = await store.usageTotals();
    if (beforeUsage.attempts != afterUsage.attempts ||
        beforeUsage.reportedTokens != afterUsage.reportedTokens ||
        beforeSettings !=
            jsonEncode((await AiRepository(store).settings(1)).toJson()) ||
        beforeRanges != await ranges() ||
        (await scratch.usageTotals()).attempts != 0) {
      throw StateError(
        'Markdown probe changed permissions, preferences or AI ledger',
      );
    }
    final originalHash = (await sha256.bind(original.openRead()).first)
            .toString(),
        managedHash = (await sha256.bind(File(book.path).openRead()).first)
            .toString(),
        imageHash =
            (await sha256
                    .bind(
                      File('${root.path}/markdown-input/stress.png').openRead(),
                    )
                    .first)
                .toString();
    if (originalHash != input['sourceSha256'] ||
        managedHash != originalHash ||
        imageHash != input['imageSha256']) {
      throw StateError('Markdown input or original was modified');
    }
    await File('${root.path}/markdown-probe.json').writeAsString(
      jsonEncode({
        'synthetic': true,
        'realApiRequests': 0,
        'cycles': 4,
        'sourceUnits': book.units,
        'sourceBlocks': book.blocks,
        'sourceSha256': originalHash,
        'imageSha256': imageHash,
        'imageBytes': input['imageBytes'],
        'sourcePreserved': true,
        'canonicalOffsetsPreserved': true,
        'targets': targets,
        'positions': positions,
        'cacheBytesBefore': cacheBefore,
        'cacheBytesOpen': cacheOpen,
        'cacheBytesClosed': cacheClosed,
        'mainLedgerPreserved': true,
        'mainSettingsPreserved': true,
        'mainReadRangesPreserved': true,
        'mountedPagesAfterClose': 0,
        'mountedImagesAfterClose': 0,
        'parseBatchBlocks': 32,
        'windowBlocks': 2,
        'forcedGc': false,
        'globalCacheCleared': false,
        'limits': 'Separate owned twenty-million-unit Markdown scratch database, production import and reader; callback navigation, synthetic RGB noise PNG, no physical gestures.',
      }),
    );
  } finally {
    await scratch.close();
  }
}
