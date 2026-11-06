import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/helpers/reveal_control.dart';
import 'analysis_reader_test.dart' show screenshot, until;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native candidate-only duplicate and explicit full legacy check preserve a thousand-book library',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned diagnostic output required');
      }
      const seedRoot =
          'D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954';
      final marker =
          jsonDecode(await File('$seedRoot/report.json').readAsString()) as Map;
      if (marker['verified'] != true ||
          marker['units'] != 20000000 ||
          marker['realRequests'] != 0) {
        throw StateError('Verified synthetic source required');
      }
      final root = await Directory(output).createTemp('identity-v043-');
      final originals = Directory('${root.path}/originals'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      Future<int> count(String table) async =>
          (await store
                  .customSelect('SELECT count(*) n FROM $table')
                  .getSingle())
              .read<int>('n');
      try {
        final imported = await BookImportJob(store, originals).run(
          '原始大书.txt',
          File('$seedRoot/originals/navigation-20m.txt').openRead(),
        );
        expect(imported.status, BookImportStatus.imported);
        final book = imported.bookId!, primary = (await store.books()).single;
        final identity = (await store.originalFingerprint(book))!.fingerprint;
        expect(primary.units, 20000000);
        await store.saveReadingState(
          book,
          const ReadingState(offset: 26902, fontSize: 22),
        );
        final quote = await store.selection(book, 0, 20);
        await store.saveQuote(quote);
        await store.transaction(() async {
          for (var i = 0; i < 999; i++) {
            const text = '仅用于核对的合成旧书。';
            final file = File('${originals.path}/legacy-$i.txt');
            await file.writeAsString(text);
            final id = await store.addBook('合成旧书 $i', file.path);
            await store.addBlocks(id, [const TextBlock(0, 0, text)]);
            await store.setState(id, 'ready');
          }
          final file = File('${originals.path}/unsupported.pdf');
          await file.writeAsString('%PDF synthetic unsupported legacy');
          final pdf = await store.addBook('旧 PDF 样本', file.path, kind: 'pdf');
          await store.setState(pdf, 'ready');
          await store.customStatement('DELETE FROM original_fingerprints');
        });
        expect(await count('books'), 1001);
        expect(await count('original_fingerprints'), 0);
        var visited = 0, parserCalls = 0;
        final hashedRows = <int>{};
        final first = await BookImportJob(store, originals).run(
          '改名的大书.txt',
          File(primary.path).openRead(),
          reuseExisting: true,
          chooseEncoding: (_, _) async =>
              throw StateError('Duplicate must not ask for encoding'),
          onProgress: (_) => parserCalls++,
          onIdentityProgress: (progress) {
            if (progress.done > visited) visited = progress.done;
            if (progress.bytesRead > 0) hashedRows.add(progress.done);
          },
        );
        expect(first.status, BookImportStatus.existing);
        expect(first.bookId, book);
        expect(first.notice, isEmpty);
        expect(visited, 1001);
        expect(hashedRows, {0});
        expect(await count('original_fingerprints'), 1);
        var rescanned = false;
        final second = await BookImportJob(store, originals).run(
          '再次改名.txt',
          File(primary.path).openRead(),
          reuseExisting: true,
          onIdentityProgress: (_) => rescanned = true,
          onProgress: (_) => parserCalls++,
        );
        expect(second.status, BookImportStatus.existing);
        expect(second.bookId, book);
        expect(rescanned, false);
        expect(parserCalls, 0);
        await store.customStatement('VACUUM INTO ?', [
          '${root.path}/candidate-index.sqlite',
        ]);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: MaterialApp(
              home: LibraryMaintenancePage(
                store: store,
                root: root,
                container: root,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await revealControl(tester, find.text('核对旧书文件'));
        await tester.tap(find.text('核对旧书文件'));
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/manual-ready.png');
        await tester.tap(find.text('开始核对'));
        await until(tester, () async {
          final status = find.byKey(const ValueKey('original-identity-status'));
          return status.evaluate().isNotEmpty &&
              (tester.widget<Text>(status).data?.contains('本轮核对完成') ?? false) &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty;
        });
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/manual-complete.png');
        expect(await count('original_fingerprints'), 1000);
        expect(await count('books'), 1001);
        expect((await store.readingState(book)).offset, 26902);
        expect((await store.quotes(book)).single.text, quote.text);
        expect(await count('read_ranges'), 0);
        expect((await store.usageTotals()).attempts, 0);
        expect(await fingerprintLocalFile(File(primary.path)), identity);
        final files = await originals
            .list(followLinks: false)
            .where((entry) => entry is File)
            .length;
        expect(files, 1001);
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'version': '0.43.0',
            'schema': 25,
            'bookId': book,
            'bookCount': 1001,
            'managedFiles': files,
            'source': primary.path,
            'sourceUnits': primary.units,
            'sourceBytes': identity.bytes,
            'sourceSha256': identity.sha256,
            'firstLegacyRowsVisited': visited,
            'firstLegacyHashedBooks': hashedRows.length,
            'candidateSnapshot': 'candidate-index.sqlite',
            'firstFingerprints': 1,
            'fullFingerprints': await count('original_fingerprints'),
            'knownDuplicateSkippedLegacy': !rescanned,
            'parserCallbacks': parserCalls,
            'selectedSource': [book, 0, 20, quote.text],
            'retainedOffset': 26902,
            'realApiRequests': 0,
            'profilePeakRssBytes': ProcessInfo.maxRss,
          }),
        );
      } catch (error, stack) {
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox());
        await store.close();
      }
    },
  );
}
