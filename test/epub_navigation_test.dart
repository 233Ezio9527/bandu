import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml_events.dart';

Future<List<EpubNavEntry>> nav(String xml, {bool ncx = false}) =>
    parseEpubNavigation(
      Stream.fromIterable(parseEvents(xml)),
      'OPS/navigation/toc.xhtml',
      ncx: ncx,
    );

void main() {
  test('internal targets preserve same-document fragments and reject external or escaped paths', () {
    expect(EpubTarget.resolve('OPS/Text/book.xhtml', '#note%20one')!.toRow(), [
      'OPS/Text/book.xhtml',
      'note one',
    ]);
    expect(
      EpubTarget.resolve('OPS/nav.xhtml', 'Text/%E7%AB%A0.xhtml#one')!.toRow(),
      ['OPS/Text/章.xhtml', 'one'],
    );
    expect(
      EpubTarget.resolve('OPS/Text/book.xhtml', '../other.xhtml#back')!.toRow(),
      ['OPS/other.xhtml', 'back'],
    );
    for (final invalid in [
      'https://example.invalid/one',
      '//host/one',
      'file:///C:/private',
      'javascript:alert(1)',
      '../../../outside.xhtml',
      '%2e%2e/%2e%2e/%2e%2e/outside',
      '/absolute.xhtml',
      'one.xhtml?token=x',
      'one%00.xhtml',
      'a%5cb.xhtml',
      'one#bad%00id',
      '%XX',
    ]) {
      expect(
        EpubTarget.resolve('OPS/Text/book.xhtml', invalid),
        isNull,
        reason: invalid,
      );
    }
    expect(EpubTarget.resolve('https://example.invalid/one', '#part'), isNull);
  });
  test(
    'EPUB3 toc keeps nested groups and authored order while ignoring landmarks',
    () async {
      final result = await nav(
        '''<html xmlns:epub="http://www.idpf.org/2007/ops"><body>
      <nav epub:type="landmarks"><ol><li><a href="ignore.xhtml">忽略</a></li></ol></nav>
      <nav epub:type="toc"><ol><li><span> 第一部分 </span><ol>
      <li><a href="../Text/a.xhtml#first"><b>第一</b> 章</a></li>
      <li><a href="../Text/b.xhtml">第二章</a></li></ol></li>
      <li><a href="../Text/c.xhtml">尾声</a></li></ol></nav></body></html>''',
      );
      expect(result.map((e) => e.title), ['第一部分', '第一 章', '第二章', '尾声']);
      expect(result.map((e) => e.depth), [0, 1, 1, 0]);
      expect(result.map((e) => e.parent), [null, 0, 0, null]);
      expect(result.first.target, isNull);
      expect(result[1].target!.toRow(), ['OPS/Text/a.xhtml', 'first']);
      expect(result[3].ordinal, 3);
    },
  );
  test(
    'NCX navMap keeps hierarchy, Unicode titles and content fragments',
    () async {
      final result = await nav(
        '''<ncx><navMap><navPoint id="a"><navLabel><text> 开端 </text></navLabel>
      <content src="../Text/a.xhtml"/><navPoint id="b"><navLabel><text>银狐与旅人</text></navLabel>
      <content src="../Text/a.xhtml#fox"/></navPoint></navPoint></navMap></ncx>''',
        ncx: true,
      );
      expect(result.map((e) => e.title), ['开端', '银狐与旅人']);
      expect(result[1].parent, 0);
      expect(result[1].depth, 1);
      expect(result[1].target!.toRow(), ['OPS/Text/a.xhtml', 'fox']);
    },
  );
  test('missing or blocked targets stay non-clickable and long labels remain grapheme safe', () async {
    final emoji = '👩🏽‍🚀';
    final result = await nav(
      '<html><nav role="doc-toc"><ol>'
      '<li><a href="https://example.invalid">外部目标</a></li>'
      '<li/><li><a href="../Text/a.xhtml">${emoji * 100}</a></li>'
      '</ol></nav></html>',
    );
    expect(result.length, 2);
    expect(result.first.target, isNull);
    expect(result.last.title.length, lessThanOrEqualTo(200));
    expect(result.last.title.length % emoji.length, 0);
  });
  test('metadata limits bound nested navigation and item allocation', () async {
    await expectLater(
      nav(
        '<nav role="doc-toc">${'<ol><li><span>组</span>' * 33}'
        '${'</li></ol>' * 33}</nav>',
      ),
      throwsFormatException,
    );
    await expectLater(
      nav(
        '<nav role="doc-toc"><ol>'
        '${'<li><a href="../a.xhtml">章</a></li>' * 20001}'
        '</ol></nav>',
      ),
      throwsFormatException,
    );
  });
}
