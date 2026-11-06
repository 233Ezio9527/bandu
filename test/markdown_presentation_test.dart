import 'package:bandu_reader/core/markdown_presentation.dart';
import 'package:bandu_reader/core/text_filter_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'headings and emphasis overlay canonical offsets without replacing text',
    () {
      const text = '# 河岸\n\n银狐**等候**旅人，*不确定*原因。\n';
      final result = MarkdownPresentation().add(text, 100);
      expect(result.runs.first.style.scale, 2);
      expect(result.runs.first.style.bold, isTrue);
      expect(removeHidden(text, 100, result.syntax), '河岸\n\n银狐等候旅人，不确定原因。\n');
      final bold = result.runs.singleWhere(
        (r) => r.start == 100 + text.indexOf('等候'),
      );
      expect(bold.end - bold.start, 2);
      expect(bold.style.bold, isTrue);
    },
  );
  test(
    'image references keep complete source spans and do not load resources',
    () {
      const text =
          '![河边插图](images/river.png)\n![远程](https://example.invalid/a.png)\n';
      final result = MarkdownPresentation().add(text, 0);
      expect(result.images.map((i) => i.target), [
        'images/river.png',
        'https://example.invalid/a.png',
      ]);
      expect(
        text.substring(result.images.first.start, result.images.first.end),
        '![河边插图](images/river.png)',
      );
      expect(result.images.first.alt, '河边插图');
    },
  );
  test('paired inline code stays literal inside its delimiters', () {
    const text = '代码 `**不是粗体** ![图](a.png)` 之后 **是粗体**\n';
    final result = MarkdownPresentation().add(text, 0);
    expect(result.images, isEmpty);
    expect(
      removeHidden(text, 0, result.syntax),
      '代码 **不是粗体** ![图](a.png) 之后 是粗体\n',
    );
    expect(result.runs.where((r) => r.style.bold), hasLength(1));
  });
  test('fenced code spans blocks and shorter fences do not close it', () {
    final parser = MarkdownPresentation();
    const first = '````dart\n**保持原样**\n',
        second = '```\n![图](a.png)\n````\n# 标题\n';
    final a = parser.add(first, 0), b = parser.add(second, first.length);
    expect(a.runs, isEmpty);
    expect(b.images, isEmpty);
    expect(b.runs.single.style.bold, isTrue);
    expect(
      removeHidden(second, first.length, b.syntax),
      '```\n![图](a.png)\n\n标题\n',
    );
  });
  test('unclosed emphasis and links remain visible', () {
    const text = '银狐**等候，*旅人 [未闭合](路径\n';
    final result = MarkdownPresentation().add(text, 0);
    expect(result.syntax, isEmpty);
    expect(result.runs, isEmpty);
    expect(result.images, isEmpty);
  });
  test('links show labels and keep targets outside the displayed text', () {
    const text = '阅读[河岸](chapter.md#river)之后\n';
    final result = MarkdownPresentation().add(text, 0);
    expect(removeHidden(text, 0, result.syntax), '阅读河岸之后\n');
    expect(result.runs.single.style.underline, isTrue);
  });
  test(
    'a split line cannot create a heading or fence at the next block edge',
    () {
      final parser = MarkdownPresentation();
      parser.add('普通长段落', 0);
      expect(parser.add('# 仍是原段落\n', 6).runs, isEmpty);
    },
  );
  test(
    'bounded input rejects an accidental whole-book presentation request',
    () {
      expect(
        () => MarkdownPresentation().add('字' * 65537, 0),
        throwsArgumentError,
      );
      expect(() => MarkdownPresentation().add('字', -1), throwsArgumentError);
    },
  );
}
