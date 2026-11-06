import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/ai_usage_page.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_repository_test.dart' show MemoryVault;
import '../test/helpers/reveal_control.dart';
import '../test/reading_workflow_test.dart' show settleDatabase;
import 'analysis_reader_test.dart' show screenshot, until;

/// Real SSE transport, redirected only by this owned native test to loopback.
class _LoopbackRequest extends ChatRequest {
  _LoopbackRequest(this.primary, this.backup);
  final Uri primary, backup;
  @override
  Stream<ChatEvent> stream(
    ApiProfile profile,
    String key,
    List<Map<String, String>> messages, {
    Uri? testEndpoint,
  }) => super.stream(
    profile,
    key,
    messages,
    testEndpoint: profile.id == 'p' ? primary : backup,
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native opt-in backup, real loopback SSE, retained versions and immutable receipts',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty) throw StateError('Owned output required');
      final root = await Directory(output).createTemp('fallback-v037-'),
          capture = GlobalKey();
      final store = ReaderStore(File('${root.path}/reader.sqlite')),
          ai = AiRepository(store);
      final primary = await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          backup = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final wire = <Map<String, Object?>>[];
      var backupCalls = 0, protocolValid = true;
      const text = '第一章 河岸\n银狐在桥边等候，猜测朋友是否会来。';
      final sourceHash = sha256.convert(utf8.encode(text)).toString();
      Future<void> serve(HttpRequest request, String role) async {
        try {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          final messages = body['messages'] as List,
              quote = jsonDecode(
                (messages.last as Map)['content'] as String,
              ) as Map;
          final authorization =
              request.headers.value(HttpHeaders.authorizationHeader) ==
              (role == 'p'
                  ? 'Bearer synthetic-primary'
                  : 'Bearer synthetic-backup');
          final hash = sha256
              .convert(utf8.encode(quote['选文'] as String))
              .toString();
          protocolValid &=
              authorization &&
              hash == sourceHash &&
              body['max_tokens'] == 256 &&
              body['model'] == (role == 'p' ? 'primary' : 'backup') &&
              (body['stream_options'] as Map?)?['include_usage'] == true;
          wire.add({
            'profile': role,
            'model': body['model'],
            'maxTokens': body['max_tokens'],
            'authorizationMatched': authorization,
            'sourceSha256Utf8': hash,
            'includeUsage': true,
          });
          if (role == 'p') {
            request.response.statusCode = 503;
          } else {
            backupCalls++;
            request.response.headers.contentType = ContentType(
              'text',
              'event-stream',
              charset: 'utf-8',
            );
            request.response.write(
              'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {'content': '### 备用回答 $backupCalls\n\n'},
                  },
                ],
              })}\n\n',
            );
            await request.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 80));
            request.response.write(
              'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {'content': '银狐可能在等待朋友，这是推测。'},
                  },
                ],
              })}\n\n',
            );
            request.response.write(
              'data: ${jsonEncode({
                'choices': [
                  {'delta': {}, 'finish_reason': 'stop'},
                ],
                'usage': {
                  'prompt_tokens': 10,
                  'completion_tokens': 2,
                  'total_tokens': 12,
                  'prompt_tokens_details': {'cached_tokens': 4},
                },
              })}\n\ndata: [DONE]\n\n',
            );
          }
        } catch (_) {
          protocolValid = false;
          request.response.statusCode = 500;
        } finally {
          await request.response.close();
        }
      }

      primary.listen((request) => serve(request, 'p'));
      backup.listen((request) => serve(request, 'b'));
      try {
        final id = (await BookImportJob(
          store,
          Directory('${root.path}/originals'),
        ).run('原创备用接口样本.txt', Stream.value(utf8.encode(text)))).bookId!;
        await ai.saveProfile(
          const ApiProfile(
            id: 'p',
            name: '本地主接口',
            baseUrl: 'https://primary.invalid',
            model: 'primary',
            isDefault: true,
            retries: 1,
            maxTokens: 256,
            requestUsage: true,
            pricing: ApiPricing(
              model: 'primary',
              currency: 'CNY',
              inputMicroPerMillion: 2000000,
              outputMicroPerMillion: 3000000,
            ),
          ),
        );
        await ai.saveProfile(
          const ApiProfile(
            id: 'b',
            name: '本地备用',
            baseUrl: 'https://backup.invalid',
            model: 'backup',
            retries: 0,
            maxTokens: 512,
            requestUsage: true,
            pricing: ApiPricing(
              model: 'backup',
              currency: 'USD',
              inputMicroPerMillion: 1000000,
              outputMicroPerMillion: 2000000,
            ),
          ),
        );
        await ai.saveSettings(
          id,
          const CompanionSettings(profileId: 'p', recall: false, length: '简短'),
        );
        final vault = MemoryVault()
          ..values.addAll({'p': 'synthetic-primary', 'b': 'synthetic-backup'});
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: store,
              library: Directory('${root.path}/originals'),
              container: root,
              vault: vault,
              requestFactory: () => _LoopbackRequest(
                Uri.parse('http://127.0.0.1:${primary.port}/chat'),
                Uri.parse('http://127.0.0.1:${backup.port}/chat'),
              ),
            ),
          ),
        );
        await settleDatabase(tester);
        await revealControl(tester, find.text('原创备用接口样本'));
        await tester.tap(find.text('原创备用接口样本'));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('本书伴读设置'));
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        final fallback = find.widgetWithText(
          DropdownButtonFormField<String>,
          '备用 API（默认关闭）',
        );
        expect(
          tester.widget<DropdownButtonFormField<String>>(fallback).initialValue,
          '',
        );
        await revealControl(tester, fallback);
        await tester.tap(fallback);
        await tester.pumpAndSettle();
        await tester.tap(find.text('本地备用 · backup').last);
        await tester.pumpAndSettle();
        final save = find.text('保存本书设置');
        await revealControl(tester, save);
        await tester.tap(save);
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        expect((await ai.settings(id)).fallbackProfileId, 'b');
        await screenshot(capture, '${root.path}/configured-reader.png');
        await until(
          tester,
          () async => (await store.readRanges(
            id,
            0,
            text.length,
          )).any((r) => r.start == 0 && r.end >= text.length),
        );
        final body = tester.state<EpubSurfaceState>(
          find.byType(EpubSurface).first,
        );
        final start = body.pointForSource(0),
            end = body.pointForSource(text.length);
        expect(start, isNotNull);
        expect(end, isNotNull);
        final gesture = await tester.startGesture(
          start! + const Offset(0, 8),
          kind: ui.PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 40));
        await gesture.moveTo(end! + const Offset(0, 8));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        await tester.tap(find.text('解释选文'));
        await until(
          tester,
          () async => (await ai.history(id)).any((r) => r.status == 'complete'),
        );
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        final first = (await ai.history(id)).single;
        expect(first.source.text, text);
        expect(first.profile.id, 'b');
        expect(first.usage, 12);
        await screenshot(capture, '${root.path}/backup-answer.png');
        final regenerate = find.text('重新生成 · 保留此版本');
        await tester.ensureVisible(regenerate);
        await tester.pumpAndSettle();
        expect(regenerate.hitTestable(), findsOneWidget);
        await tester.tap(regenerate);
        await until(tester, () async {
          final rows = await ai.history(id);
          return rows.length == 2 && rows.first.status == 'complete';
        });
        await settleDatabase(tester);
        await tester.pumpAndSettle();
        final versions = await ai.history(id);
        expect(versions.first.parentId, first.id);
        expect(versions.last.content, first.content);
        expect(versions.every((r) => r.profile.id == 'b'), true);
        expect(versions.first.content, contains('备用回答 2'));
        await screenshot(capture, '${root.path}/regenerated-answer.png');
        final menu = find.byWidgetPredicate(
          (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
        );
        tester.widget<PopupMenuButton<String>>(menu).onSelected!('usage');
        await until(
          tester,
          () async => find.byType(AiUsagePage).evaluate().isNotEmpty,
        );
        await until(
          tester,
          () async =>
              find.text('按保存单价估算 0.000028 USD · 2 次尝试').evaluate().isNotEmpty,
        );
        await tester.pumpAndSettle();
        await screenshot(capture, '${root.path}/actual-usage.png');
        expect(protocolValid, true);
        expect(wire.map((r) => r['profile']).toList(), [
          'p',
          'p',
          'b',
          'p',
          'p',
          'b',
        ]);
        expect((await store.usageTotals()).attempts, 6);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        final archive = await LibraryBackup(
          store,
          root,
          root,
        ).create(Directory('${root.path}/backup'));
        final restored = await LibraryBackup(
          store,
          root,
          root,
        ).inspect(archive);
        final book = (await store.books()).single;
        expect(
          (await sha256.bind(File(book.path).openRead()).first).toString(),
          sourceHash,
        );
        await File('${root.path}/wire.json').writeAsString(jsonEncode(wire));
        await File('${root.path}/result.json').writeAsString(
          jsonEncode({
            'version': '0.37.0',
            'schema': 21,
            'syntheticOnly': true,
            'realApiRequests': 0,
            'loopbackRequests': wire.length,
            'book': id,
            'units': text.length,
            'originalSha256': sourceHash,
            'managedSource': book.path,
            'versions': versions.map((v) => v.id).toList(),
            'fallbackInitiallyDisabled': true,
            'mouseSelectionVerified': true,
            'oldVersionPreserved': true,
            'protocolValidated': protocolValid,
            'backup': archive.path,
            'restoredDirectory': restored.directory,
          }),
        );
        expect(tester.takeException(), isNull);
      } catch (error, stack) {
        if (capture.currentContext != null) {
          await screenshot(capture, '${root.path}/error.png');
        }
        await File('${root.path}/error.txt').writeAsString('$error\n$stack');
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await primary.close(force: true);
        await backup.close(force: true);
        await store.close();
      }
    },
  );
}
