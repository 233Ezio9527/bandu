import 'dart:convert';
import 'dart:math';

import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/recall.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/text_search.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/session.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:characters/characters.dart';

import 'dart:io';

import 'ai_repository_test.dart' show MemoryVault;
import 'conversation_test.dart' show ImmediateRequest, until, DelayedVault;

String reference(String text, List<String> patterns) {
  final flags = List<bool>.filled(text.length, false);
  for (final word in patterns) {
    var from = 0;
    while (true) {
      final at = text.indexOf(word, from);
      if (at < 0) break;
      for (var i = at; i < at + word.length; i++) {
        flags[i] = true;
      }
      from = at + 1;
    }
  }
  final out = StringBuffer();
  var offset = 0;
  for (final c in text.characters) {
    if (!flags.sublist(offset, offset + c.length).any((v) => v)) {
      out.write(c);
    }
    offset += c.length;
  }
  return out.toString();
}

void main() {
  late ReaderStore store;
  setUp(() => store = ReaderStore.forTest(NativeDatabase.memory()));
  tearDown(() => store.close());
  Future<int> book(List<String> bodies) async {
    final id = await store.addBook('过滤测试', 'fixture.txt');
    var start = 0;
    await store.addBlocks(id, [
      for (var i = 0; i < bodies.length; i++)
        (() {
          final b = TextBlock(i, start, bodies[i]);
          start = b.end;
          return b;
        })(),
    ]);
    await store.setState(id, 'ready');
    return id;
  }

  test('literal automaton agrees with independent overlapping and Unicode reference', () {
    final random = Random(140014);
    for (var n = 0; n < 300; n++) {
      final chars = List.generate(
        160,
        (_) => 'abc😀xyz'.characters.elementAt(random.nextInt(7)),
      );
      final text = chars.join(), words = <String>{};
      for (var k = 0; k < 12; k++) {
        final at = random.nextInt(150);
        words.add(chars.skip(at).take(1 + random.nextInt(8)).join());
      }
      final policy = TextFilterPolicy(words.map(TextFilterRule.new).toList());
      expect(
        policy.redact(text),
        reference(text, words.toList()),
        reason: 'sample $n',
      );
      expect(maskHidden(text, 0, policy.hidden(text)).length, text.length);
      expect(
        TextFilterPolicy(
          words.toList().reversed.map(TextFilterRule.new).toList(),
        ).version,
        policy.version,
      );
    }
    expect(
      TextFilterPolicy([const TextFilterRule('👩'), const TextFilterRule('e')])
          .redact('甲👩‍🔬e\u0301乙'),
      '甲乙',
    );
    expect(
      TextFilterPolicy([const TextFilterRule('(a+)+\$')]).redact('甲(a+)+\$乙'),
      '甲乙',
    );
    expect(
      () => TextFilterPolicy([const TextFilterRule('')]),
      throwsArgumentError,
    );
    expect(
      () => TextFilterPolicy([TextFilterRule(String.fromCharCode(0xd800))]),
      throwsArgumentError,
    );
  });
  test('matching options preserve case and whitespace choices across split storage and configuration reload', () async {
    final id = await book([
      '甲广 \n告链',
      '\t接乙 ADver',
      't\nisement 丙 advertisement',
    ]);
    final raw = (await store.window(id, 0, count: 3)).text;
    await store.saveTextFilters(id, [
      const TextFilterRule('广告链接'),
      const TextFilterRule('Advertisement', caseSensitive: false),
    ]);
    expect((await store.selection(id, 0, raw.length)).displayText, '甲乙  丙 ');
    final rules = (await store.filterPolicy(id)).rules;
    expect(rules.first.ignoreWhitespace, true);
    expect(rules.last.caseSensitive, false);
    await store.saveTextFilters(id, [
      const TextFilterRule('广告链接', ignoreWhitespace: false),
      const TextFilterRule('Advertisement'),
    ]);
    expect((await store.selection(id, 0, raw.length)).displayText, raw);
    final hash = (await store.filterPolicy(id)).version;
    await store.saveTextFilters(id, [
      const TextFilterRule('广告链接'),
      const TextFilterRule('Advertisement'),
    ]);
    expect((await store.filterPolicy(id)).version, isNot(hash));
  });
  test('cross-block and partial quote projections retain canonical coordinates and persisted quotes', () async {
    final id = await book(['前广告', '链接后👩‍🔬文']);
    final original = await store.selection(id, 0, 12);
    await store.saveQuote(original);
    await store.saveTextFilters(id, [
      const TextFilterRule('广告链接'),
      const TextFilterRule('👩'),
    ]);
    final current = await store.selection(id, 0, 12);
    expect(current.text, original.text);
    expect(current.displayText, '前后文');
    expect((await store.selection(id, 2, 7)).displayText, '后');
    final window = await store.window(id, 0, count: 1);
    expect(window.text, '前广告');
    expect(window.maskedText, '前\u200b\u200b');
    expect(window.select(0, 3).displayText, '前');
    expect((await store.quotes(id)).single.displayText, '前后文');
    final raw = await store.customSelect('SELECT body FROM quotes').getSingle();
    expect(raw.read<String>('body'), original.text);
    await store.saveTextFilters(id, [
      const TextFilterRule('广告链接', enabled: false),
    ]);
    expect((await store.selection(id, 0, 12)).displayText, original.text);
  });
  test('per-book rules merge configuration, allow PDF AI projection, exclude comics and do not mutate reads', () async {
    final id = await book(['原文广告结尾']);
    final shelf = ShelfRepository(store, Directory.systemTemp);
    await shelf.saveReading(id, const ReadingOptions(lineHeight: 2.2));
    await store.markRead(id, [const SourceRange(0, 2)]);
    await store.saveTextFilters(id, [const TextFilterRule('广告')]);
    expect((await shelf.reading(id)).lineHeight, 2.2);
    expect((await store.readStatistics(id)).units, 2);
    final other = await book(['原文广告结尾']);
    expect((await store.selection(other, 0, 6)).displayText, '原文广告结尾');
    final pdf = await store.addBook('PDF', 'test.pdf', kind: 'pdf');
    await store.saveTextFilters(pdf, [const TextFilterRule('广告')]);
    expect((await store.filterPolicy(pdf)).active, true);
    expect((await store.readStatistics(pdf)).units, 0);
    final comic = await store.addBook('漫画', 'test.cbz', kind: 'comic');
    await expectLater(
      store.saveTextFilters(comic, [const TextFilterRule('广告')]),
      throwsStateError,
    );
    expect((await store.filterPolicy(comic)).active, false);
  });
  test('first saved filter retains default typography when reopened, and later settings preserve rules', () async {
    final id = await book(['故事广告结尾']);
    await store.saveTextFilters(id, [const TextFilterRule('广告')]);
    final shelf = ShelfRepository(store, Directory.systemTemp);
    expect(await shelf.reading(id), const ReadingOptions());
    await shelf.saveReading(
      id,
      const ReadingOptions(font: 'serif', lineHeight: 2.2),
    );
    expect((await store.filterPolicy(id)).rules.single.text, '广告');
    expect((await store.selection(id, 0, 6)).displayText, '故事结尾');
  });
  test('strict coverage bridges separators around fully hidden paragraphs without admitting unread letters', () async {
    const text = '银狐\n\n广告链接\n\n旅人';
    final id = await book([text]);
    await store.saveTextFilters(id, [const TextFilterRule('广告链接')]);
    expect(
      await store.permitsSource(
        id,
        SourceRange(0, text.length),
        visible: [
          const SourceRange(0, 2),
          SourceRange(text.length - 2, text.length),
        ],
        position: 0,
      ),
      true,
    );
    expect(
      await store.permitsSource(
        id,
        SourceRange(0, text.length),
        visible: [
          const SourceRange(0, 2),
          SourceRange(text.length - 1, text.length),
        ],
        position: 0,
      ),
      false,
    );
  });
  test('search, recall and strict coverage exclude hidden text and bridge only hidden holes', () async {
    const text = '银狐广告链接过桥。广告链接尾页';
    final id = await book([text]);
    await store.markRead(id, [SourceRange(0, text.length)]);
    await store.ensureRecallIndex(id);
    await store.clearRead(id);
    await store.saveTextFilters(id, [const TextFilterRule('广告链接')]);
    expect(
      await store.permitsSource(
        id,
        const SourceRange(0, 8),
        visible: [const SourceRange(0, 2), const SourceRange(6, 8)],
        position: 0,
      ),
      true,
    );
    expect(
      await store.permitsSource(
        id,
        const SourceRange(0, 9),
        visible: [const SourceRange(0, 2), const SourceRange(6, 8)],
        position: 0,
      ),
      false,
    );
    expect(
      await store.permitsSource(
        id,
        const SourceRange(2, 6),
        visible: [],
        position: 0,
      ),
      false,
    );
    final access = TextSearchAccess(bookId: id, position: 0, strict: false);
    expect((await store.searchText(access, '广告')).hits, isEmpty);
    final hit = (await store.searchText(access, '过桥')).hits.single;
    expect(hit.start, 6);
    expect(hit.excerpt.text, '过桥。');
    await store.markRead(id, [SourceRange(0, text.length)]);
    expect(
      await store.searchRecall(
        RecallAccess(bookId: id, position: text.length, historical: true),
        '广告链接',
      ),
      isEmpty,
    );
    final recalls = await store.searchRecall(
      RecallAccess(bookId: id, position: text.length, historical: true),
      '银狐',
    );
    expect(recalls, isNotEmpty);
    expect(recalls.first.displayText, contains('银狐'));
    expect(recalls.first.displayText, isNot(contains('广告')));
  });
  test('new AI requests strip ads, reject affected old branches, and regenerate without old version dependency', () async {
    final id = await book(['银狐广告链接过桥。']);
    final source = await store.selection(id, 0, 9);
    final repo = AiRepository(store);
    const profile = ApiProfile(
      id: 'one',
      name: '测试',
      baseUrl: 'https://example.com',
      model: 'test',
    );
    const settings = CompanionSettings(
      profileId: 'one',
      strict: false,
      recall: false,
    );
    await repo.saveProfile(profile);
    await repo.saveSettings(id, settings);
    final old = await repo.create(source, profile, settings);
    await repo.save(old.update(content: '旧解释广告链接', status: 'complete'));
    await store.saveTextFilters(id, [const TextFilterRule('广告链接')]);
    await expectLater(repo.validateFilteredHistory(old), throwsStateError);
    final captured = <List<Map<String, String>>>[];
    final vault = MemoryVault();
    await vault.write('one', 'fake');
    final session = CompanionSession(
      repo,
      vault,
      requestFactory: () => ImmediateRequest(captured.add),
    );
    addTearDown(session.dispose);
    await session.explain(source, settings, parentId: old.id);
    expect(captured.single.last['content'], isNot(contains('广告')));
    expect(jsonDecode(captured.single.last['content']!)['选文'], '银狐过桥。');
    final fresh = session.current!;
    expect(fresh.filterVersion, isNotEmpty);
    expect((await repo.byId(old.id))!.content, '旧解释广告链接');
    await repo.validateFilteredHistory(fresh);
    await session.followUp(fresh, '为什么过桥？');
    await until(() => !session.busy);
    expect(captured.length, 2);
    expect(captured.last.toString(), isNot(contains('旧解释')));
    expect(captured.last.toString(), isNot(contains('广告')));
  });
  test(
    'filter change during asynchronous key read aborts before network',
    () async {
      final id = await book(['银狐广告链接过桥。']);
      final source = await store.selection(id, 0, 9);
      final repo = AiRepository(store);
      const profile = ApiProfile(
        id: 'one',
        name: '测试',
        baseUrl: 'https://example.com',
        model: 'test',
      );
      const settings = CompanionSettings(
        profileId: 'one',
        strict: false,
        recall: false,
      );
      await repo.saveProfile(profile);
      await repo.saveSettings(id, settings);
      final vault = DelayedVault(), sent = <List<Map<String, String>>>[];
      final session = CompanionSession(
        repo,
        vault,
        requestFactory: () => ImmediateRequest(sent.add),
      );
      addTearDown(session.dispose);
      final job = session.explain(source, settings);
      await vault.ready.future;
      await store.saveTextFilters(id, [const TextFilterRule('广告链接')]);
      vault.release.complete('fake');
      await job;
      expect(sent, isEmpty);
    },
  );
}
