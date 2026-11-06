import 'dart:io';

import 'package:bandu_reader/core/comic_source.dart';
import 'package:bandu_reader/ui/comic_images.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'decode width bounds raster area, long sides and never upscales source',
    () {
      final landscape = ComicImage(File('not-read.jpg'), 12000, 3000);
      final portrait = ComicImage(File('not-read.jpg'), 2000, 30000);
      for (final image in [landscape, portrait]) {
        for (final android in [true, false]) {
          final width = image.decodeWidth(8000, 4, android: android, zoom: 8);
          final height = width * image.height / image.width;
          expect(width, lessThanOrEqualTo(4096));
          expect(height, lessThanOrEqualTo(16384));
          expect(
            width * height,
            lessThanOrEqualTo(android ? 8000000 : 12000000),
          );
          expect(width, lessThanOrEqualTo(image.width));
        }
      }
      expect(
        ComicImage(
          File('not-read.png'),
          320,
          480,
        ).decodeWidth(1000, 4, android: false, zoom: 8),
        320,
      );
    },
  );
  test('cache reuses one decoded header, retry replaces only owned page and close preserves original', () async {
    final root = await Directory.systemTemp.createTemp('bandu-image-cache-');
    final original = await File('test/fixtures/comics/natural.cbz')
        .copy(p.join(root.path, 'original.cbz'));
    final pages = await indexComicArchive(original.path);
    final cache = ComicImageCache(original.path);
    try {
      final first = await cache.load(pages[0]);
      final repeated = await cache.load(pages[0]);
      expect(first.file.path, repeated.file.path);
      expect(first.width, 320);
      expect(first.height, 480);
      await cache.retry(0);
      final retry = await cache.load(pages[0]);
      expect(retry.file.path, isNot(first.file.path));
      expect(await first.file.exists(), false);
      expect(await retry.file.exists(), true);
      final session = retry.file.parent;
      await cache.close();
      expect(await session.exists(), false);
      expect(await original.exists(), true);
      expect(
        await original.readAsBytes(),
        await File('test/fixtures/comics/natural.cbz').readAsBytes(),
      );
      await expectLater(cache.load(pages[0]), throwsStateError);
    } finally {
      await cache.close();
      await root.delete(recursive: true);
    }
  });
}
