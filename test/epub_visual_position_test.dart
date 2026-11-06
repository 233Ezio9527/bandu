import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_visual_position.dart';
import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const position = EpubVisualPosition(
    offset: 0,
    document: 'Text/two.xhtml',
    resource: 'Images/cover.png',
    occurrence: 1,
    fraction: .35,
  );
  test('image identity distinguishes documents and repeated resources at the same text coordinate', () {
    final restored = EpubVisualPosition.decode(
      jsonDecode(jsonEncode(position.toJson())),
    )!;
    expect(restored.sameImage(position), true);
    expect(restored.fraction, .35);
    expect(restored.at(.6).sameImage(position), true);
    expect(
      restored.sameImage(
        const EpubVisualPosition(
          offset: 0,
          document: 'Text/one.xhtml',
          resource: 'Images/cover.png',
          occurrence: 1,
        ),
      ),
      false,
    );
    expect(
      restored.sameImage(
        const EpubVisualPosition(
          offset: 0,
          document: 'Text/two.xhtml',
          resource: 'Images/cover.png',
        ),
      ),
      false,
    );
  });
  for (final field in [
    'offset',
    'occurrence',
    'fraction',
    'resource',
    'document',
  ]) {
    test('invalid $field is ignored without interpreting a resource path', () {
      final map = position.toJson();
      map[field] = switch (field) {
        'fraction' => double.nan,
        'resource' => '',
        'document' => 'x' * 4097,
        _ => -1,
      };
      expect(EpubVisualPosition.decode(map), isNull);
    });
  }
  test('old and unrelated setting shapes have no visual anchor', () {
    for (final value in [
      null,
      {},
      [],
      {'offset': '0'},
      'ignored',
    ]) {
      expect(EpubVisualPosition.decode(value), isNull);
    }
  });
  test('saving and clearing an image anchor preserves all unrelated book preferences', () async {
    final store = ReaderStore.forTest(NativeDatabase.memory());
    final shelf = ShelfRepository(store, Directory('unused-visual-position'));
    try {
      final id = await store.addBook('图片书', 'images.epub');
      await store.addBlocks(id, [const TextBlock(0, 0, '正文')]);
      await store.setState(id, 'ready');
      await shelf.saveReading(
        id,
        const ReadingOptions(font: 'serif', margin: 32),
      );
      await store.saveReadingState(
        id,
        const ReadingState(offset: 1, fontSize: 25, chapterOrdinal: 0),
      );
      await shelf.saveEpubVisualPosition(id, position);
      expect((await shelf.epubVisualPosition(id))!.sameImage(position), true);
      expect((await shelf.reading(id)).font, 'serif');
      expect((await store.readingState(id)).offset, 1);
      await shelf.saveEpubVisualPosition(id, null);
      expect(await shelf.epubVisualPosition(id), null);
      expect((await shelf.reading(id)).margin, 32);
      expect((await store.readStatistics(id)).units, 0);
      expect((await store.usageTotals()).attempts, 0);
    } finally {
      await store.close();
    }
  });
  test(
    'publishing a new original does not inherit an old image anchor',
    () async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final shelf = ShelfRepository(
        store,
        Directory('unused-visual-source-version'),
      );
      try {
        Future<int> source(String path, String hash) async {
          final id = await store.addBook('书', path);
          await store.addBlocks(id, [const TextBlock(0, 0, '正文')]);
          await store.setState(id, 'ready');
          await store.saveOriginalFingerprint(
            id,
            '书.epub',
            'epub',
            SourceFingerprint(hash * 64, 2),
          );
          return id;
        }

        final old = await source('old.epub', 'a'),
            next = await source('next.epub', 'b');
        await shelf.saveReading(old, const ReadingOptions(font: 'serif'));
        await shelf.saveEpubVisualPosition(old, position);
        await store.publishSourceVersion(
          await store.sourceUpdateTarget(old),
          next,
        );
        expect(
          (await shelf.epubVisualPosition(old))!.sameImage(position),
          true,
        );
        expect(await shelf.epubVisualPosition(next), null);
        expect((await shelf.reading(next)).font, 'serif');
        expect((await store.readStatistics(next)).units, 0);
      } finally {
        await store.close();
      }
    },
  );
}
