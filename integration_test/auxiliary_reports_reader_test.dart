import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/chapter_sheet.dart';
import 'package:bandu_reader/ui/epub_note_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/import_analysis_prompt.dart';
import 'package:bandu_reader/ui/reports_page.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/epub_ingest_test.dart' show fixture;
import '../test/helpers/epub_navigation_scenario.dart' show textPoint;
import '../test/helpers/picker_stub.dart';
import '../test/helpers/reveal_control.dart';
import '../test/reading_workflow_test.dart' show settleDatabase;
import 'analysis_reader_test.dart' show screenshot, until;

Future<Uint8List> _picture(String label, Color color) async {
  final recorder = ui.PictureRecorder();
  final drawing = Canvas(recorder);
  drawing.drawRect(const Rect.fromLTWH(0, 0, 400, 120), Paint()..color = color);
  final text = TextPainter(
    text: TextSpan(
      text: label,
      style: const TextStyle(fontSize: 30, color: Colors.white),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  text.paint(drawing, const Offset(24, 36));
  text.dispose();
  final picture = recorder.endRecording(),
      image = await picture.toImage(400, 120);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return bytes!.buffer.asUint8List();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native auxiliary notes, image boundaries and optional report directions',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned diagnostic output required');
      final root = await Directory(output)
              .createTemp('auxiliary-reports-v035-'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      final previousPicker = FilePicker.platform;
      var requests = 0;
      tester.testTextInput.register();
      try {
        const front =
                '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/front.png"/></svg>',
            back =
                '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/back.png"/></svg>';
        final source = await fixture(
          root,
          documents: [
            '$front<h1 id="opening">河岸开篇</h1><p>银狐沿河行走，读到<a href="../Notes/notes.xhtml#fox" role="doc-noteref">种族注释</a>后停下来思考。</p>',
            back,
          ],
          manifestExtra: '<item id="notes" href="Notes/notes.xhtml" media-type="application/xhtml+xml"/>',
          assets: {
            'OEBPS/Images/front.png': await _picture(
              'SYNTHETIC FRONT',
              const Color(0xff176c55),
            ),
            'OEBPS/Images/back.png': await _picture(
              'SYNTHETIC BACK',
              const Color(0xff79502b),
            ),
            'OEBPS/Notes/notes.xhtml': utf8.encode(
              '<html><body><p>不相关的其他注释</p><aside id="fox"><p>银狐是河岸种族的一员。</p></aside><p>不相关的另一个结局</p></body></html>',
            ),
          },
        );
        final sourceHash = (await sha256.bind(source.openRead()).first)
            .toString();
        FilePicker.platform = FixturePicker([
          PlatformFile(
            name: '附属注释原生样本.epub',
            path: source.path,
            size: await source.length(),
            readStream: source.openRead(),
          ),
        ]);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              requestFactory: () {
                requests++;
                throw StateError('External requests forbidden');
              },
            ),
          ),
        );
        await settleDatabase(tester);
        await tester.tap(find.text('导入'));
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('import-review-confirm'))
              .evaluate()
              .any((entry) => (entry.widget as FilledButton).onPressed != null),
        );
        expect(await store.books(), isEmpty);
        expect(requests, 0);
        await tester.tap(find.byKey(const ValueKey('import-review-confirm')));
        await until(
          tester,
          () async =>
              find.byType(ImportAnalysisPrompt).evaluate().isNotEmpty &&
              find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        await screenshot(capture, '${root.path}/import-choice.png');
        final book = (await store.books()).single,
            before = (await store.window(
              (await store.books()).single.id,
              0,
            )).text;
        expect(before, isNot(contains('河岸种族的一员')));
        final noteLabel = find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().contains('种族注释'),
        );
        await Scrollable.ensureVisible(
          tester.element(noteLabel),
          alignment: .2,
        );
        await settleDatabase(tester);
        await tester.tapAt(textPoint(tester, '种族注释'));
        await until(
          tester,
          () async => find.text('银狐是河岸种族的一员。').evaluate().isNotEmpty,
        );
        expect(find.byType(EpubNotePage), findsOneWidget);
        expect(find.textContaining('不相关的其他注释'), findsNothing);
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/auxiliary-note.png');
        await tester.pageBack();
        await settleDatabase(tester);
        await tester.tap(find.byTooltip('章节目录'));
        await settleDatabase(tester);
        final chapter = (await store.chapters(book.id)).last;
        final target = find.widgetWithText(ListTile, chapter.title);
        await tester.scrollUntilVisible(
          target,
          100,
          scrollable: find
              .descendant(
                of: find.byType(ChapterSheet),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await settleDatabase(tester);
        await until(
          tester,
          () async => find.byType(Image).evaluate().isNotEmpty,
        );
        expect(
          tester
              .widgetList<EpubSurface>(find.byType(EpubSurface))
              .single
              .window
              .presentation
              .where((r) => r.image != null)
              .single
              .image,
          'OEBPS/Images/back.png',
        );
        await tester.tap(find.byTooltip('返回书架'));
        await settleDatabase(tester);
        expect((await store.readingState(book.id)).offset, book.units);
        await revealControl(tester, find.text('附属注释原生样本'));
        await tester.tap(find.text('附属注释原生样本'));
        await settleDatabase(tester);
        expect(
          tester
              .widgetList<EpubSurface>(find.byType(EpubSurface))
              .single
              .window
              .start,
          book.units,
        );
        await screenshot(capture, '${root.path}/final-image-page.png');
        // Chapter buttons do not add a return-stack entry; select the opening.
        await tester.tap(find.byTooltip('章节目录'));
        await settleDatabase(tester);
        final opening = (await store.chapters(book.id)).first;
        await tester.tap(find.widgetWithText(ListTile, opening.title));
        await settleDatabase(tester);
        await store.markRead(book.id, [SourceRange(0, book.units)]);
        await AiRepository(
          store,
        ).saveSettings(book.id, const CompanionSettings(historicalRead: true));
        final job = await store.createAnalysisJob(
          bookId: book.id,
          mode: 'full',
          units: book.units,
          revision: (await store.analysisOptions(book.id)).revision,
          tokenLimit: 0,
          totalSegments: 1,
          focus: '',
          source: {},
          estimate: {},
        );
        await store.appendAnalysisSegments(job, [
          AnalysisSegmentDraft(
            0,
            0,
            book.units,
            sha256.convert(utf8.encode(before)).toString(),
          ),
        ]);
        await store.finishAnalysisPreparation(job);
        final segment = (await store.nextAnalysisSegment(job, full: true))!;
        final material = await store.createAnalysisOutput(
          segment.id,
          sha256.convert(utf8.encode('native-seed')).toString(),
          {
            'bookId': book.id,
            'start': 0,
            'end': book.units,
            'text': before,
            'hidden': [],
          },
          {},
          {},
        );
        await store.finishAnalysisOutput(
          material,
          '{"summary":"银狐沿河行走","facts":[]}',
          '银狐沿河行走',
          [],
        );
        await tester.tap(find.text('深度报告（可选）'));
        await settleDatabase(tester);
        expect(find.byType(ReportsPage), findsOneWidget);
        final direction = find.widgetWithText(FilterChip, '世界观、设定与动物种族');
        await revealControl(tester, direction);
        await tester.tap(direction);
        await tester.pumpAndSettle();
        final custom = find.byType(TextField).first;
        await revealControl(tester, custom);
        await tester.enterText(custom, '重点看动物种族的生态关系');
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/report-directions.png');
        final prepare = find.text('准备报告（不请求 AI）');
        await revealControl(tester, prepare);
        await tester.tap(prepare);
        await until(
          tester,
          () async => (await store.reports(book.id)).any((r) => r.prepared),
        );
        await settleDatabase(tester);
        final report = (await store.reports(book.id)).single;
        expect(report.focus, '情节、人物与关系；世界观、设定与动物种族；重点看动物种族的生态关系');
        await revealControl(tester, find.text(report.focus));
        await screenshot(capture, '${root.path}/prepared-report.png');
        expect((await store.window(book.id, 0)).text, before);
        expect(requests, 0);
        expect((await store.usageTotals()).attempts, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        final service = LibraryBackup(store, root, root),
            archive = await service.create(Directory('${root.path}/backup'));
        final preview = await service.inspect(archive);
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.35.0',
            'schema': store.schemaVersion,
            'book': book.id,
            'units': book.units,
            'sourceSha256': sourceHash,
            'managedSource': book.path,
            'canonicalSha256Utf8': sha256
                .convert(utf8.encode(before))
                .toString(),
            'reportFocus': report.focus,
            'reportStatus': report.status,
            'auxiliaryTextAppended': false,
            'originalPreserved': true,
            'realApiRequests': requests,
            'backup': archive.path,
            'restoredDirectory': preview.directory,
            'syntheticOnly': true,
          }),
        );
        expect(tester.takeException(), isNull);
      } catch (e, stack) {
        if (capture.currentContext != null) {
          await screenshot(capture, '${root.path}/error.png');
        }
        await File('${root.path}/error.txt').writeAsString('$e\n$stack');
        rethrow;
      } finally {
        FilePicker.platform = previousPicker;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await store.close();
      }
    },
  );
}
