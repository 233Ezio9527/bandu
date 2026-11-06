import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_storage.dart';
import 'package:bandu_reader/data/cleanup_references.dart';
import 'package:bandu_reader/data/generated_cleanup.dart';
import 'package:bandu_reader/data/generated_cleanup_commit.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'book_storage_test.dart' show fixture;

void main() {
  const profile = ApiProfile(
    id: 'offline-cleanup',
    name: '离线合成',
    baseUrl: 'https://example.invalid',
    model: 'synthetic',
  );

  test(
    'cleanup invalidation is delivered after commit and storage counts retained marker metadata',
    () => fixture((root, store, book) async {
      final ai = AiRepository(store);
      final output = (await ai.create(
        await store.selection(book, 0, 3),
        profile,
        const CompanionSettings(),
      )).update(content: '长篇解释🦊' * 100000, status: 'complete');
      await ai.save(output);
      final before = await BookStorage(store, root).usage(book);
      final cleanup = GeneratedCleanup(store);
      final review = await CleanupReferenceScanner(cleanup)
          .scan([await cleanup.inspect(book, 'explanation', output.id)]);
      final events = <Set<(String, int)>>[];
      final committedBodies = <Future<String>>[];
      final subscription = store.generatedRemovals.listen((event) {
        events.add(event);
        committedBodies.add(ai.byId(output.id).then((row) => row!.content));
        expect(() => event.clear(), throwsUnsupportedError);
      });
      try {
        final receipt = await GeneratedCleanupCommitter(
          cleanup,
          available: () => true,
        ).commit(review);
        expect(receipt.payloadBytes, utf8.encode(output.content).length);
        expect(events, [
          {('explanation', output.id)},
        ]);
        expect(await Future.wait(committedBodies), ['']);
        final after = await BookStorage(store, root).usage(book);
        final marker = await store.customSelect(
          '''SELECT octet_length(kind)+octet_length(preview_sha256)+octet_length(removed) n
        FROM removed_generated WHERE kind='explanation' AND row_id=${output.id}''',
        ).getSingle();
        expect(marker.read<int>('n'), greaterThan(64));
        // Retained identity and cleanup metadata consume space too; this is a
        // payload estimate, not a claim that SQLite's file shrank immediately.
        expect(
          after.contentBytes['解释与聊天版本'],
          greaterThan(marker.read<int>('n')),
        );
        expect(
          before.contentBytes['解释与聊天版本']! - after.contentBytes['解释与聊天版本']!,
          greaterThan(utf8.encode(output.content).length - 1000),
        );
      } finally {
        await subscription.cancel();
      }
    }),
  );

  test(
    'cancelled transaction emits no cleanup notification or false removal state',
    () => fixture((root, store, book) async {
      final ai = AiRepository(store);
      final output = (await ai.create(
        await store.selection(book, 0, 3),
        profile,
        const CompanionSettings(),
      )).update(content: '仍需保留的正文', status: 'complete');
      await ai.save(output);
      final cleanup = GeneratedCleanup(store);
      final review = await CleanupReferenceScanner(cleanup)
          .scan([await cleanup.inspect(book, 'explanation', output.id)]);
      final events = <Set<(String, int)>>[];
      final subscription = store.generatedRemovals.listen(events.add);
      var cancelled = false;
      try {
        await expectLater(
          GeneratedCleanupCommitter(cleanup, available: () => true).commit(
            review,
            cancelled: () => cancelled,
            onProgress: (_, _) {
              cancelled = true;
            },
          ),
          throwsStateError,
        );
        expect(events, isEmpty);
        expect(await store.generatedRemoved('explanation', output.id), isFalse);
        expect((await ai.byId(output.id))!.content, output.content);
      } finally {
        await subscription.cancel();
      }
    }),
  );
}
