import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-epub-nav-');
  });
  tearDown(() => root.delete(recursive: true));
  const navDoc = '''<html xmlns:epub="http://www.idpf.org/2007/ops"><body>
    <nav epub:type="toc"><ol><li><span>第一部分</span><ol>
    <li><a href="Text/第0.xhtml#fox">银狐</a></li></ol></li></ol></nav></body></html>''';
  const content = '''<h1 id="opening">开端</h1><p id="fox">银狐<a href="#note" role="doc-noteref">1</a>经过桥边。</p>
    <aside id="note"><p>这是注释。<a href="#fox">返回</a></p></aside>
    <p><a href="https://example.invalid">外部文字</a><a name="end"/></p>''';
  test(
    'zero-text SVG image links retain their source document identity',
    () async {
      final file = await fixture(
        root,
        documents: [
          '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><a xlink:href="第1.xhtml#dest">'
              '<image xlink:href="../Images/cover.png"/></a></svg>',
          '<h1 id="dest">正文</h1>',
        ],
        assets: {
          'OEBPS/Images/cover.png': base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a9XcAAAAASUVORK5CYII=',
          ),
        },
      );
      final source = EpubSource(
        file.path,
        capturePresentation: true,
        captureNavigation: true,
      );
      await source.read().join();
      final link = source.links.single;
      expect(link.start, 0);
      expect(link.end, 0);
      expect(link.sourceDocument, 'OEBPS/Text/第0.xhtml');
      expect(link.target.toRow(), ['OEBPS/Text/第1.xhtml', 'dest']);
    },
  );
  test('navigation, anchor and link extraction leaves every canonical character unchanged', () async {
    final file = await fixture(
      root,
      documents: [content],
      manifestExtra: '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
      assets: {'OEBPS/nav.xhtml': utf8.encode(navDoc)},
    );
    final plain = await EpubSource(file.path).read().join(),
        metadata = EpubSource(
          file.path,
          capturePresentation: true,
          captureNavigation: true,
        );
    expect(await metadata.read().join(), plain);
    expect(metadata.navigation.map((e) => e.title), ['第一部分', '银狐']);
    expect(metadata.anchors.first.target.toRow(), ['OEBPS/Text/第0.xhtml', '']);
    final fox = metadata.anchors.singleWhere((a) => a.target.fragment == 'fox');
    expect(fox.offset, plain.indexOf('银狐'));
    final note = metadata.anchors.singleWhere(
      (a) => a.target.fragment == 'note',
    );
    expect(note.offset, plain.indexOf('这是注释'));
    final link = metadata.links.singleWhere((link) => link.noteref);
    expect(plain.substring(link.start, link.end), '1');
    expect(link.target.toRow(), ['OEBPS/Text/第0.xhtml', 'note']);
    expect(metadata.links, hasLength(2));
    expect(metadata.anchors.any((a) => a.target.fragment == 'end'), true);
  });
  test(
    'NCX fallback and malformed navigation preserve readable source',
    () async {
      final file = await fixture(
        root,
        documents: [content],
        spineAttributes: 'toc="ncx"',
        manifestExtra:
            '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
            '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
        assets: {
          'OEBPS/nav.xhtml': utf8.encode('<html><nav>'),
          'OEBPS/toc.ncx': utf8.encode(
            '<ncx><navMap><navPoint><navLabel><text>目录备用</text></navLabel>'
            '<content src="Text/第0.xhtml#fox"/></navPoint></navMap></ncx>',
          ),
        },
      );
      final plain = await EpubSource(file.path).read().join(),
          source = EpubSource(file.path, captureNavigation: true);
      expect(await source.read().join(), plain);
      expect(source.navigation.single.title, '目录备用');
      expect(source.navigationNotice, isEmpty);
    },
  );
  test('worker ACK batches stream dense IDs and links without changing source blocks', () async {
    const count = 2000;
    final file = await fixture(
      root,
      documents: [
        '<p>${List.generate(count, (n) => '<a id="n$n" href="#n$n">词</a>').join()}</p>',
      ],
      manifestExtra: '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
      assets: {'OEBPS/nav.xhtml': utf8.encode(navDoc)},
    );
    final blocks = <TextBlock>[],
        anchors = <EpubAnchor>[],
        links = <EpubLink>[];
    var anchorBatches = 0, linkBatches = 0;
    final result = await IngestJob().run(
      file.path,
      (batch) async {
        blocks.addAll(batch);
      },
      (_) {},
      onPresentation: (batch) async {
        expect(batch.length, lessThanOrEqualTo(256));
      },
      onAnchors: (batch) async {
        expect(batch.length, lessThanOrEqualTo(256));
        anchors.addAll(batch);
        anchorBatches++;
      },
      onLinks: (batch) async {
        expect(batch.length, lessThanOrEqualTo(256));
        links.addAll(batch);
        linkBatches++;
      },
      onNavigation: (entries, notice) async {
        expect(entries, hasLength(2));
        expect(notice, isEmpty);
      },
    );
    final plain = await EpubSource(file.path).read().join();
    expect(blocks.map((b) => b.text).join(), plain);
    expect(result.units, plain.length);
    expect(anchors, hasLength(count + 1));
    expect(links, hasLength(count));
    expect(anchorBatches, greaterThan(1));
    expect(linkBatches, greaterThan(1));
    expect(links.last.start, count - 1);
    expect(links.last.end, count);
  });
}
