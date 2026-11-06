import 'dart:convert';

/// Presentation is an overlay. Source text and its UTF-16 offsets never change.
class EpubRun {
  const EpubRun(this.start, this.end, this.style, {this.image, this.document});
  final int start;
  final int end;
  final EpubStyle style;
  final String? image;
  final String? document;
  List<Object?> toRow() => [start, end, style.encode(), image, document];
  factory EpubRun.fromRow(List<dynamic> r) => EpubRun(
    r[0] as int,
    r[1] as int,
    EpubStyle.decode(r[2] as String),
    image: r[3] as String?,
    document: r.length > 4 ? r[4] as String? : null,
  );
}

class EpubStyle {
  const EpubStyle({
    this.scale = 1,
    this.bold = false,
    this.italic = false,
    this.align = 'left',
    this.indent = 0,
    this.height = 1.8,
    this.underline = false,
    this.color,
  });
  final double scale, indent, height;
  final bool bold, italic, underline;
  final String align;
  final int? color;
  String encode() => jsonEncode([
    scale,
    bold,
    italic,
    align,
    indent,
    height,
    underline,
    color,
  ]);
  factory EpubStyle.decode(String json) {
    final r = jsonDecode(json) as List<dynamic>;
    return EpubStyle(
      scale: (r[0] as num).toDouble(),
      bold: r[1] as bool,
      italic: r[2] as bool,
      align: r[3] as String,
      indent: (r[4] as num).toDouble(),
      height: (r[5] as num).toDouble(),
      underline: r[6] as bool,
      color: r[7] as int?,
    );
  }
}

class EpubElement {
  EpubElement(this.tag, this.id, this.classes, this.style);
  final String tag, id;
  final Set<String> classes;
  final EpubStyle style;
}

/// A deliberately bounded CSS subset for reflowable novels. No URL loading,
/// scripting, font downloads, generated content, or layout execution.
class EpubCss {
  final _rules =
      <({List<String> selector, Map<String, String> values, int weight})>[];
  int get ruleCount => _rules.length;
  void append(EpubCss stylesheet) {
    if (_rules.length + stylesheet._rules.length > 5000) {
      throw const FormatException('EPUB 样式规则过多');
    }
    _rules.addAll(stylesheet._rules);
  }

  void add(String css) {
    if (css.length > 1024 * 1024) throw const FormatException('EPUB 样式表过大');
    css = css.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
    for (final match in RegExp(r'([^{}]+)\{([^{}]*)\}').allMatches(css)) {
      for (final raw in match[1]!.split(',')) {
        final selector = raw.trim();
        if (selector.length > 256 || selector.contains(RegExp(r'[:@\[+~]'))) {
          continue;
        }
        final parts = selector.replaceAll('>', ' ').split(RegExp(r'\s+'));
        if (parts.isEmpty || parts.length > 16) continue;
        if (_rules.length >= 5000) throw const FormatException('EPUB 样式规则过多');
        _rules.add((
          selector: parts,
          values: _declarations(match[2]!),
          weight:
              RegExp('#').allMatches(selector).length * 100 +
              RegExp(r'\.').allMatches(selector).length * 10 +
              parts.where((p) => RegExp(r'^[a-zA-Z]').hasMatch(p)).length,
        ));
      }
    }
  }

  EpubStyle compute(
    String tag,
    String id,
    Set<String> classes,
    String inline,
    List<EpubElement> ancestors,
  ) {
    final inherited = ancestors.isEmpty
        ? const EpubStyle()
        : ancestors.last.style;
    final values = <String, String>{};
    if (RegExp(r'^h[1-6]$').hasMatch(tag)) {
      values['font-size'] =
          '${[2.0, 1.5, 1.25, 1.1, 1.0, 1.0][int.parse(tag[1]) - 1]}em';
      values['font-weight'] = 'bold';
      values['text-indent'] = '0';
    }
    if (tag == 'b' || tag == 'strong') values['font-weight'] = 'bold';
    if (tag == 'i' || tag == 'em') values['font-style'] = 'italic';
    if (tag == 'small') values['font-size'] = '.8em';
    if (tag == 'u') values['text-decoration'] = 'underline';
    final winners = <String, int>{};
    for (final rule in _rules) {
      if (!_matches(rule.selector.last, tag, id, classes)) continue;
      var a = ancestors.length - 1;
      var s = rule.selector.length - 2;
      while (s >= 0 && a >= 0) {
        final parent = ancestors[a--];
        if (_matches(rule.selector[s], parent.tag, parent.id, parent.classes)) {
          s--;
        }
      }
      if (s >= 0) continue;
      for (final entry in rule.values.entries) {
        if (rule.weight >= (winners[entry.key] ?? -1)) {
          values[entry.key] = entry.value;
          winners[entry.key] = rule.weight;
        }
      }
    }
    values.addAll(_declarations(inline));
    final size = _length(values['font-size'], inherited.scale, inherited.scale);
    final weight = values['font-weight'];
    final fontStyle = values['font-style'];
    final decoration = values['text-decoration'];
    return EpubStyle(
      scale: size.clamp(.5, 3),
      bold: weight == null
          ? inherited.bold
          : weight == 'bold' ||
                weight == 'bolder' ||
                (int.tryParse(weight) ?? 0) >= 600,
      italic: fontStyle == null
          ? inherited.italic
          : fontStyle == 'italic' || fontStyle == 'oblique',
      align: values['text-align'] ?? inherited.align,
      indent: _length(
        values['text-indent'],
        size,
        inherited.indent,
      ).clamp(0, 8),
      height: _lineHeight(values['line-height'], size, inherited.height),
      underline: decoration == null
          ? inherited.underline
          : decoration.contains('underline'),
      color: _color(values['color']) ?? inherited.color,
    );
  }

  static bool _matches(
    String selector,
    String tag,
    String id,
    Set<String> classes,
  ) {
    if (!RegExp(r'^(\*|[\w-]+)?([.#][\w-]+)*$').hasMatch(selector)) {
      return false;
    }
    final t = RegExp(r'^[\w-]+').firstMatch(selector)?.group(0);
    if (t != null && t.toLowerCase() != tag) return false;
    for (final m in RegExp(r'([.#])([\w-]+)').allMatches(selector)) {
      if (m[1] == '#' ? m[2] != id : !classes.contains(m[2])) return false;
    }
    return true;
  }

  static Map<String, String> _declarations(String text) => {
    for (final declaration in text.split(';'))
      if (declaration.indexOf(':') > 0)
        declaration
            .substring(0, declaration.indexOf(':'))
            .trim()
            .toLowerCase(): declaration
            .substring(declaration.indexOf(':') + 1)
            .trim()
            .toLowerCase()
            .replaceAll('!important', '')
            .trim(),
  };
  static double _length(String? value, double parent, double fallback) {
    if (value == null) return fallback;
    final match = RegExp(r'^([+-]?(?:\d*\.)?\d+)(em|rem|%|px|pt)?$')
        .firstMatch(value);
    if (match == null) return fallback;
    final n = double.tryParse(match[1]!) ?? 0;
    return switch (match[2]) {
      'em' => n * parent,
      'rem' => n,
      '%' => n / 100 * parent,
      'px' => n / 20,
      'pt' => n / 15,
      _ => n,
    };
  }

  static double _lineHeight(String? value, double scale, double fallback) {
    if (value == null || value == 'normal') return fallback;
    final plain = double.tryParse(value);
    return (plain ??
            _length(value, scale, fallback * scale) / scale.clamp(.5, 3))
        .clamp(1, 3);
  }

  static int? _color(String? value) {
    if (value == null) return null;
    final named = {
      'red': 0xffff0000,
      'blue': 0xff0000ff,
      'black': 0xff000000,
      'gray': 0xff808080,
    };
    if (named.containsKey(value)) return named[value];
    if (RegExp(r'^#[0-9a-f]{3}$').hasMatch(value)) {
      value = '#${value[1] * 2}${value[2] * 2}${value[3] * 2}';
    }
    return RegExp(r'^#[0-9a-f]{6}$').hasMatch(value)
        ? 0xff000000 | int.parse(value.substring(1), radix: 16)
        : null;
  }
}
