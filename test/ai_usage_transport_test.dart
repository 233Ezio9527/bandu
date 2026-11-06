import 'package:bandu_reader/data/schema_version.dart';

import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/chat_client.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/task_routes.dart';
import 'package:bandu_reader/ai/usage_tracked_request.dart';
import 'package:bandu_reader/data/migration_snapshot.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'helpers/legacy_schema.dart';

void main() {
  test('real local HTTP retry and duplicate trailing SSE usage produce one known and one unknown attempt', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final book = await store.addBook('协议用量', '/local.txt');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var calls = 0;
    server.listen((request) async {
      calls++;
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      expect(body['model'], 'requested-model');
      expect(body['stream_options'], {'include_usage': true});
      if (calls == 1) {
        request.response.statusCode = 500;
        request.response.write('no private echo');
      } else {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': '解释😀'},
              },
            ],
          })}\n\n',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {'delta': {}, 'finish_reason': 'stop'},
            ],
            'usage': {'total_tokens': 13},
          })}\n\n',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [],
            'usage': {'total_tokens': 13},
          })}\n\n',
        );
        request.response.write('data: [DONE]\n\n');
      }
      await request.response.close();
    });
    try {
      const profile = ApiProfile(
        id: 'local',
        name: '本地模拟',
        baseUrl: 'https://example.invalid/v1',
        model: 'requested-model',
        retries: 1,
        timeoutSeconds: 10,
        requestUsage: true,
      );
      final request = UsageTrackedRequest(
        ChatRequest(),
        store: store,
        bookId: book,
        task: AiTask.followUp,
      );
      final events = await request.stream(
        profile,
        'test-only-key',
        [
          {'role': 'user', 'content': '本地测试'},
        ],
        testEndpoint: Uri.parse(
          'http://127.0.0.1:${server.port}/chat/completions',
        ),
      ).toList();
      expect(calls, 2);
      expect(events.map((e) => e.text).join(), '解释😀');
      final rows = await store.usageAttempts(bookId: book);
      expect(rows.map((r) => r.state), ['complete', 'retried']);
      expect(rows.first.model, 'requested-model');
      expect(rows.first.outputBytes, 10);
      expect(rows.first.reportedTotal, 13);
      expect(rows.last.reportedTotal, isNull);
      final totals = await store.usageTotals(bookId: book);
      expect(totals.reportedTokens, 13);
      expect(totals.calls, 1);
      expect(totals.attempts, 2);
      expect(totals.unknownAttempts, 1);
    } finally {
      await server.close(force: true);
      await store.close();
    }
  });
  test('schema15 upgrade snapshots old data and creates an empty ledger without inventing past usage', () async {
    final root = await Directory.systemTemp.createTemp('bandu-usage-migrate-');
    final path = '${root.path}/reader.sqlite';
    var store = ReaderStore(File(path));
    try {
      final book = await store.addBook('旧书', '/old.txt');
      await store.addBlocks(book, [const TextBlock(0, 0, '正文')]);
      await store.saveQuote(await store.selection(book, 0, 2));
      await store.close();
      final raw = sqlite3.open(path);
      removeFutureFixtureTables(raw, 15);
      raw.execute('PRAGMA user_version=15');
      raw.close();
      final snapshot = await snapshotBeforeUpgrade(path);
      expect(snapshot, isNotNull);
      final old = sqlite3.open(snapshot!, mode: OpenMode.readOnly);
      try {
        expect(old.select('PRAGMA user_version').single.values.single, 15);
        expect(
          old.select(
            "SELECT name FROM sqlite_master WHERE name='ai_usage_attempts'",
          ),
          isEmpty,
        );
        expect(old.select('SELECT body FROM quotes').single['body'], '正文');
      } finally {
        old.close();
      }
      store = ReaderStore(File(path));
      expect((await store.quotes(book)).single.text, '正文');
      expect((await store.usageTotals()).calls, 0);
      expect(await store.usageAttempts(), isEmpty);
      final check = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(
          check.select('PRAGMA user_version').single.values.single,
          readerSchemaVersion,
        );
      } finally {
        check.close();
      }
    } finally {
      await store.close();
      await root.delete(recursive: true);
    }
  });
}
