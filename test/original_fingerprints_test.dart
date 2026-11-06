import 'dart:convert';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

SourceFingerprint fingerprint(String text) =>
    (SourceFingerprintBuilder()..add(utf8.encode(text))).finish();

void main() {
  test('original file name survives title edits and duplicate lookup preserves reading records', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final book = await store.addBook('旧书名', '/managed.txt');
    const text = '银狐等待。';
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
    await store.saveQuote(await store.selection(book, 0, 2));
    await store.saveReadingState(
      book,
      const ReadingState(offset: 3, fontSize: 22),
    );
    await store.saveOriginalFingerprint(
      book,
      '原始文件.txt',
      'txt',
      fingerprint(text),
    );
    await store.customStatement('UPDATE books SET title=? WHERE id=?', [
      '改过的书名',
      book,
    ]);
    final found = await store.duplicateOriginal('txt', fingerprint(text));
    expect(found!.book.id, book);
    expect(found.book.title, '改过的书名');
    expect((await store.originalFingerprint(book))!.name, '原始文件.txt');
    expect((await store.quotes(book)).single.text, '银狐');
    expect((await store.readingState(book)).offset, 3);
    expect((await store.usageTotals()).attempts, 0);
    expect(await store.duplicateOriginal('md', fingerprint(text)), isNull);
    expect(
      await store.duplicateOriginal('txt', fingerprint('银狐等待。\n')),
      isNull,
    );
  });
  test('fingerprints are immutable for a book and malformed metadata cannot be saved', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final book = await store.addBook('原书', '/managed.txt'),
        value = fingerprint('原文');
    await store.saveOriginalFingerprint(book, '原名.txt', 'txt', value);
    await store.saveOriginalFingerprint(book, '重命名.txt', 'txt', value);
    expect((await store.originalFingerprint(book))!.name, '原名.txt');
    await expectLater(
      store.saveOriginalFingerprint(book, '修改.txt', 'txt', fingerprint('改文')),
      throwsStateError,
    );
    await expectLater(
      store.saveOriginalFingerprint(book, '原名.txt', 'md', value),
      throwsStateError,
    );
    await expectLater(
      store.saveOriginalFingerprint(book, '原名.txt', 'bad', value),
      throwsArgumentError,
    );
    await expectLater(
      store.saveOriginalFingerprint(book, '坏\n名.txt', 'txt', value),
      throwsArgumentError,
    );
    await expectLater(
      store.saveOriginalFingerprint(
        book,
        '原名.txt',
        'txt',
        const SourceFingerprint('bad', -1),
      ),
      throwsArgumentError,
    );
    expect((await store.originalFingerprint(book))!.fingerprint, value);
  });
  test('duplicate candidates are paged individually and incomplete imports are ignored', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    addTearDown(store.close);
    final value = fingerprint('相同文件'), ids = <int>[];
    for (var i = 0; i < 3; i++) {
      final id = await store.addBook('副本$i', '/managed$i.txt');
      ids.add(id);
      await store.saveOriginalFingerprint(id, '原书.txt', 'txt', value);
      if (i > 0) await store.setState(id, 'ready');
    }
    final first = await store.duplicateOriginal('txt', value);
    expect(first!.book.id, ids[1]);
    final second = await store.duplicateOriginal(
      'txt',
      value,
      afterBookId: first.book.id,
    );
    expect(second!.book.id, ids[2]);
    expect(
      await store.duplicateOriginal('txt', value, afterBookId: second.book.id),
      isNull,
    );
  });
}
