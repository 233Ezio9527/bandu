import 'dart:io';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/source_matching.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ReaderStore store;
  late SourceMatcher matcher;
  setUp(() {
    store = ReaderStore.forTest(NativeDatabase.memory());
    matcher = SourceMatcher(
      store,
      ShelfRepository(store, Directory('unused-match')),
    );
  });
  tearDown(() => store.close());
  Future<int> book(String text) async {
    final id = await store.addBook('核对书', 'source.txt');
    final assembler = BlockAssembler(targetUnits: 64);
    await store.addBlocks(id, [...assembler.add(text), ...assembler.finish()]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      '核对书.txt',
      'txt',
      SourceFingerprint(id.toRadixString(16).padLeft(64, '0'), text.length),
    );
    return id;
  }

  const quote = '银狐👩🏽‍🚀沿河岸前行，在桥边等候失散的朋友。';
  Future<(int, int, SourceSelection)> versions(String updated) async {
    final old = await book(quote), next = await book(updated);
    await store.publishSourceVersion(await store.sourceUpdateTarget(old), next);
    return (old, next, await store.selection(old, 0, quote.length));
  }

  test('unique exact cross-block match preserves UTF16 identity and never copies read ranges', () async {
    final prefix = List.filled(123, '序').join();
    final (old, next, source) = await versions('$prefix$quote后记。');
    await store.markRead(old, [SourceRange(0, quote.length)]);
    var progress = 0;
    final result = await matcher.matchCurrent(
      source,
      canUse: (_) async => true,
      onProgress: (done, total) {
        expect(done, lessThanOrEqualTo(total));
        progress++;
      },
    );
    expect(result.status, SourceMatchStatus.matched);
    expect(result.source!.bookId, next);
    expect(result.source!.start, prefix.length);
    expect(result.source!.end, prefix.length + quote.length);
    expect(result.source!.text, quote);
    expect(progress, greaterThan(0));
    expect((await store.readStatistics(next)).units, 0);
    expect((await store.readingState(next)).offset, 0);
    expect(source.bookId, old);
  });
  test('repeated or altered text never receives a guessed match', () async {
    final (_, _, source) = await versions('$quote\n$quote');
    expect(
      (await matcher.matchCurrent(source, canUse: (_) async => true)).status,
      SourceMatchStatus.ambiguous,
    );
    final (_, _, missing) = await versions(quote.replaceFirst('等候', '寻找'));
    expect(
      (await matcher.matchCurrent(missing, canUse: (_) async => true)).status,
      SourceMatchStatus.missing,
    );
  });
  test(
    'strict range denial and filtering return no position or excerpt',
    () async {
      final (_, next, source) = await versions('新增序言。$quote');
      final restricted = await matcher.matchCurrent(
        source,
        canUse: (_) async => false,
      );
      expect(restricted.status, SourceMatchStatus.outsideScope);
      expect(restricted.source, isNull);
      await store.saveTextFilters(next, [const TextFilterRule('银狐')]);
      final hidden = await matcher.matchCurrent(
        source,
        canUse: (_) async => true,
      );
      expect(hidden.status, SourceMatchStatus.filtered);
      expect(hidden.source, isNull);
    },
  );
  test(
    'short, invalid, current or cancelled source cannot yield a jump',
    () async {
      final (old, next, source) = await versions('序言。$quote');
      expect(
        (await matcher.matchCurrent(
          await store.selection(old, 0, 2),
          canUse: (_) async => true,
        )).status,
        SourceMatchStatus.tooShort,
      );
      expect(
        (await matcher.matchCurrent(
          await store.selection(next, 3, 3 + quote.length),
          canUse: (_) async => true,
        )).status,
        SourceMatchStatus.unsupported,
      );
      await expectLater(
        matcher.matchCurrent(
          SourceSelection(old, 0, quote.length, '错$quote'),
          canUse: (_) async => true,
        ),
        throwsStateError,
      );
      await expectLater(
        matcher.matchCurrent(
          source,
          canUse: (_) async => true,
          cancelled: () => true,
        ),
        throwsStateError,
      );
    },
  );
  test(
    'another update during permission check invalidates the candidate',
    () async {
      final (_, next, source) = await versions('序言。$quote');
      await expectLater(
        matcher.matchCurrent(
          source,
          canUse: (_) async {
            final third = await book('又一次更新。$quote');
            await store.publishSourceVersion(
              await store.sourceUpdateTarget(next),
              third,
            );
            return true;
          },
        ),
        throwsStateError,
      );
    },
  );
}
