import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/companion_topic.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'reopened history: real selection, registered input and live DeepSeek follow-up',
    (tester) async {
      const fixture = String.fromEnvironment('BANDU_FIXTURE');
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      const credential = String.fromEnvironment('BANDU_AI_CREDENTIAL_FILE');
      final scratch = await (await Directory(output).create(recursive: true))
          .createTemp('topic-v06-');
      await File(fixture).copy('${scratch.path}/reader.sqlite');
      final store = ReaderStore(File('${scratch.path}/reader.sqlite'));
      final repository = AiRepository(store);
      final vault = SystemKeyVault(Directory('${scratch.path}/secrets'));
      final capture = GlobalKey();
      try {
        final book = (await store.books()).single;
        final old = (await repository.history(book.id))
            .where((v) => v.status == 'complete')
            .toList();
        expect(old.length, 2);
        final anchor = old.first;
        await repository.saveProfile(
          const ApiProfile(
            id: 'deepseek',
            name: 'DeepSeek 实测',
            baseUrl: 'https://api.deepseek.com',
            model: 'deepseek-v4-flash',
            isDefault: true,
            retries: 2,
            maxTokens: 256,
          ),
        );
        await vault.directory.create(recursive: true);
        await File(credential).copy('${vault.directory.path}/deepseek.secret');
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${scratch.path}/originals'),
              vault: vault,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(book.title));
        await tester.pumpAndSettle();
        for (
          var i = 0;
          i < 100 && find.byType(EpubSurface).evaluate().isEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final surface = tester.state<EpubSurfaceState>(
          find.byType(EpubSurface).first,
        );
        final gesture = await tester.startGesture(
          surface.pointForSource(anchor.source.start)! + const Offset(0, 10),
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveTo(
          surface.pointForSource(anchor.source.end)! + const Offset(0, 10),
        );
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(
          find.text('原文 [${anchor.source.start}, ${anchor.source.end})'),
          findsOneWidget,
        );
        await tester.tap(find.byTooltip('解释历史'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey(anchor.id)));
        await tester.pumpAndSettle();
        final discuss = find.text('追问 / 继续讨论');
        await tester.ensureVisible(discuss);
        await tester.pumpAndSettle();
        await tester.tap(discuss);
        await tester.pumpAndSettle();
        expect(find.byType(CompanionTopicPage), findsOneWidget);
        tester.testTextInput.register();
        const question = '为什么说它有警觉性？只依据选文，用两句话回答。';
        final input = find.byKey(const ValueKey('follow-up-input'));
        await tester.enterText(input, question);
        await tester.pump();
        expect(tester.widget<TextField>(input).controller!.text, question);
        await tester.tap(find.text('发送追问'));
        for (var i = 0; i < 1200; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          final rows = await repository.history(book.id);
          if (rows.length == 3 &&
              rows.first.status != 'queued' &&
              rows.first.status != 'running') {
            break;
          }
          if (i == 50 && rows.length == 2) {
            await _capture(capture, '${scratch.path}/not-submitted.png');
            fail(
              'Follow-up was not queued: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).whereType<String>().join(' | ')}',
            );
          }
        }
        final versions = await repository.history(book.id);
        await tester.pumpAndSettle();
        await _capture(capture, '${scratch.path}/follow-up.png');
        expect(versions.length, 3);
        final reply = versions.first;
        expect(
          reply.status,
          isIn(['complete', 'limited']),
          reason: reply.error,
        );
        expect(reply.content, isNotEmpty);
        expect(reply.question, question);
        expect(reply.replyTo, anchor.id);
        expect(reply.topic, anchor.topic);
        expect(reply.contextIds, [anchor.id]);
        expect((await repository.byId(old.last.id))!.content, old.last.content);
        expect((await repository.byId(anchor.id))!.content, anchor.content);
        expect(tester.takeException(), isNull);
        await File('${scratch.path}/report.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'verified': true,
            'model': reply.profile.model,
            'reopenedHistory': true,
            'frameworkInputVerified': true,
            'replyTo': reply.replyTo,
            'contextIds': reply.contextIds,
            'topic': reply.topic,
            'sourceStart': reply.source.start,
            'sourceEnd': reply.source.end,
            'status': reply.status,
            'usage': reply.usage,
            'attempts': reply.attempts,
            'oldVersionsPreserved': true,
            'rssMiB': ProcessInfo.currentRss / 1048576,
          }),
        );
      } finally {
        tester.testTextInput.unregister();
        await tester.pumpWidget(const SizedBox.shrink());
        await vault.delete('deepseek');
        await store.close();
      }
    },
  );
}

Future<void> _capture(GlobalKey key, String path) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  await File(path).writeAsBytes(bytes.buffer.asUint8List());
  image.dispose();
}
