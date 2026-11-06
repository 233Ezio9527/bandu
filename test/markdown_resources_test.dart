import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/markdown_resources.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a/mkAAAAASUVORK5CYII=',
  );
  late Directory root;
  setUp(() async {
    final parent = Directory('D:/codex-toolchains/temp/bandu');
    await parent.create(recursive: true);
    root = await parent.createTemp('md-assets-v038-');
  });
  tearDown(() async {
    // Only this test's newly created directory, never an app library or cache.
    if (!root.path
        .replaceAll('\\', '/')
        .contains('/temp/bandu/md-assets-v038-')) {
      throw StateError('Unexpected test root');
    }
    await root.delete(recursive: true);
  });
  test(
    'remote, absolute, traversal and unsupported references cannot resolve',
    () {
      for (final target in [
        'https://example.invalid/a.png',
        '//example.invalid/a.png',
        'data:image/png;base64,AA==',
        'file:///C:/a.png',
        '../a.png',
        '%2e%2e/a.png',
        'a/%2e%2e/b.png',
        '/a.png',
        r'C:\a.png',
        r'a\b.png',
        'a.png?token=x',
        'a.png#secret',
        'a.svg',
        'a.png\u0000',
      ]) {
        expect(markdownLocalResource(target), isNull, reason: target);
      }
      expect(markdownLocalResource('./images/river.png'), 'images/river.png');
    },
  );
  test(
    'a relative image is captured by value with a matching immutable digest',
    () async {
      await Directory('${root.path}/images').create();
      final file = File('${root.path}/images/river.png');
      await file.writeAsBytes(png);
      final asset = await readMarkdownAsset('images/river.png', root);
      expect(asset.notice, isEmpty);
      expect(asset.bytes, png);
      expect(asset.sha256Hex, sha256.convert(png).toString());
      await file.writeAsBytes(Uint8List.fromList(List.filled(12, 0)));
      expect(asset.bytes, png);
    },
  );
  test('missing roots and files yield explicit local notices', () async {
    expect(
      (await readMarkdownAsset('images/river.png', null)).notice,
      isNotEmpty,
    );
    expect((await readMarkdownAsset('missing.png', root)).notice, isNotEmpty);
    final blocked = await readMarkdownAsset(
      'https://example.invalid/a.png',
      root,
    );
    expect(blocked.bytes, isNull);
    expect(blocked.notice, isNotEmpty);
  });
  test('oversized and disguised non-image files are never collected', () async {
    await File('${root.path}/fake.png')
        .writeAsString('<html>not an image</html>');
    expect((await readMarkdownAsset('fake.png', root)).bytes, isNull);
    final big = await File('${root.path}/big.png').open(mode: FileMode.write);
    try {
      await big.truncate(maxMarkdownImageBytes + 1);
    } finally {
      await big.close();
    }
    expect((await readMarkdownAsset('big.png', root)).bytes, isNull);
  });
  test(
    'cancelled collection stops before accessing a referenced file',
    () async {
      await expectLater(
        readMarkdownAsset('image.png', root, cancelled: () => true),
        throwsStateError,
      );
    },
  );
}
