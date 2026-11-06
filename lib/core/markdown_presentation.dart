import 'epub_presentation.dart';
import 'read_scope.dart';

class MarkdownImageRef {
  const MarkdownImageRef(this.start, this.end, this.target, this.alt);
  final int start, end;
  final String target, alt;
}

/// Block layout is an overlay on immutable UTF-16 source coordinates. A table
/// row only stores its cells; widgets are created for a bounded row/column page.
class MarkdownBlock {
  const MarkdownBlock(
    this.start,
    this.end,
    this.kind, {
    this.depth = 0,
    this.quoteDepth = 0,
    this.marker = '',
    this.tableId,
    this.row = 0,
    this.header = false,
    this.confirmed = true,
    this.cells = const [],
    this.alignments = const [],
  });
  final int start, end, depth, quoteDepth, row;
  final String kind, marker;
  final int? tableId;
  final bool header, confirmed;
  final List<SourceRange> cells;
  final List<String> alignments;
  List<Object?> toRow({int base = 0}) => [
    start - base,
    end - start,
    kind,
    depth,
    marker,
    tableId,
    row,
    header,
    confirmed,
    [
      for (final cell in cells) [cell.start - start, cell.end - cell.start],
    ],
    alignments,
    quoteDepth,
  ];
  factory MarkdownBlock.fromRow(
    List value, {
    required int from,
    required int to,
    int base = 0,
  }) {
    if (![11, 12].contains(value.length)) {
      throw const FormatException('Invalid Markdown block');
    }
    final start = base + (value[0] as int), end = start + (value[1] as int);
    final kind = value[2] as String,
        depth = value[3] as int,
        marker = value[4] as String;
    final table = value[5] as int?, row = value[6] as int;
    final quoteDepth = value.length == 12 ? value[11] as int : 0;
    final rawCells = value[9] as List,
        align = (value[10] as List).cast<String>();
    if (start < from ||
        end <= start ||
        end > to ||
        !['quote', 'list', 'tableRow', 'tableSeparator'].contains(kind) ||
        depth < 0 ||
        depth > 32 ||
        quoteDepth < 0 ||
        quoteDepth > 32 ||
        marker.length > 12 ||
        row < 0 ||
        (table != null && (table < 0 || table > start)) ||
        rawCells.length > 4096 ||
        align.length > 4096 ||
        align.any((a) => !['left', 'center', 'right'].contains(a))) {
      throw const FormatException('Markdown block outside bounded source');
    }
    var previous = start;
    final cells = <SourceRange>[];
    for (final raw in rawCells) {
      final item = raw as List;
      if (item.length != 2) {
        throw const FormatException('Invalid Markdown cell');
      }
      final a = start + (item[0] as int), b = a + (item[1] as int);
      if (a < previous || b < a || b > end) {
        throw const FormatException('Markdown cell outside its row');
      }
      cells.add(SourceRange(a, b));
      previous = b;
    }
    if ((kind == 'tableRow' && (table == null || cells.isEmpty)) ||
        (kind == 'tableSeparator' &&
            (table == null || align.isEmpty || cells.isNotEmpty)) ||
        (['quote', 'list'].contains(kind) &&
            (table != null || cells.isNotEmpty))) {
      throw const FormatException('Inconsistent Markdown block metadata');
    }
    return MarkdownBlock(
      start,
      end,
      kind,
      depth: depth,
      quoteDepth: quoteDepth,
      marker: marker,
      tableId: table,
      row: row,
      header: value[7] as bool,
      confirmed: value[8] as bool,
      cells: cells,
      alignments: align,
    );
  }
}

class MarkdownOverlay {
  const MarkdownOverlay(
    this.runs,
    this.syntax,
    this.images, {
    this.blocks = const [],
  });
  final List<EpubRun> runs;
  final List<SourceRange> syntax;
  final List<MarkdownImageRef> images;
  final List<MarkdownBlock> blocks;
  Map<String, Object> toJson() => {
    'runs': [for (final r in runs) r.toRow()],
    'syntax': [
      for (final r in syntax) [r.start, r.end],
    ],
    'images': [
      for (final r in images) [r.start, r.end, r.target, r.alt],
    ],
    'blocks': [for (final block in blocks) block.toRow()],
  };
  factory MarkdownOverlay.fromJson(
    Map<String, dynamic> value, {
    required int from,
    required int to,
  }) {
    final runs = value['runs'] as List,
        syntax = value['syntax'] as List,
        images = value['images'] as List,
        blocks = value['blocks'] as List? ?? const [];
    if (runs.length > 4096 ||
        syntax.length > 4096 ||
        images.length > 4096 ||
        blocks.length > 4096) {
      throw const FormatException('Markdown block metadata exceeds its bound');
    }
    void range(int a, int b) {
      if (a < from || b <= a || b > to) {
        throw const FormatException(
          'Markdown metadata is outside canonical source',
        );
      }
    }

    final structures = [
      for (final block in blocks)
        MarkdownBlock.fromRow(block as List, from: from, to: to),
    ];
    if (structures.fold<int>(0, (n, b) => n + b.cells.length) > 4096) {
      throw const FormatException('Markdown cells exceed the bounded block');
    }
    return MarkdownOverlay(
      [
        for (final raw in runs)
          (() {
            final r = EpubRun.fromRow(raw as List);
            range(r.start, r.end);
            if (r.image != null || r.document != null) {
              throw const FormatException('Unexpected Markdown style resource');
            }
            return r;
          })(),
      ],
      blocks: structures,
      [
        for (final raw in syntax)
          (() {
            final r = raw as List;
            range(r[0] as int, r[1] as int);
            return SourceRange(r[0] as int, r[1] as int);
          })(),
      ],
      [
        for (final raw in images)
          (() {
            final r = raw as List;
            range(r[0] as int, r[1] as int);
            if ((r[2] as String).length > 4096 ||
                (r[3] as String).length > 4096) {
              throw const FormatException(
                'Markdown image metadata is too long',
              );
            }
            return MarkdownImageRef(
              r[0] as int,
              r[1] as int,
              r[2] as String,
              r[3] as String,
            );
          })(),
      ],
    );
  }
}

/// A source-preserving presentation pass over bounded canonical text blocks.
/// It never rewrites the imported original or removes story characters.
/// Unclosed constructs stay literal; fenced-code state continues across blocks.
class MarkdownPresentation {
  MarkdownPresentation();
  MarkdownPresentation.fromState(List<Object?> state) {
    if (![3, 8].contains(state.length) ||
        (state[0] != null && state[0] != '`' && state[0] != '~') ||
        state[1] is! int ||
        (state[1] as int) < 0 ||
        state[2] is! bool) {
      throw const FormatException('Invalid Markdown parser state');
    }
    _fence = state[0] as String?;
    _fenceLength = state[1] as int;
    _continuedLine = state[2] as bool;
    if (state.length == 8) {
      _tableId = state[3] as int?;
      _tableAlignments = (state[4] as List).cast<String>();
      _tableRow = state[5] as int;
      _candidateId = state[6] as int?;
      _candidateColumns = state[7] as int;
      if (_tableAlignments.length > 4096 ||
          _candidateColumns > 4096 ||
          _tableRow < 0 ||
          _candidateColumns < 0 ||
          _tableAlignments.any(
            (a) => !['left', 'right', 'center'].contains(a),
          )) {
        throw const FormatException('Invalid Markdown table state');
      }
    }
  }
  List<Object?> get state => [
    _fence,
    _fenceLength,
    _continuedLine,
    _tableId,
    _tableAlignments,
    _tableRow,
    _candidateId,
    _candidateColumns,
  ];
  String? _fence;
  int _fenceLength = 0;
  bool _continuedLine = false;
  int? _tableId, _candidateId;
  int _tableRow = 0, _candidateColumns = 0;
  List<String> _tableAlignments = const [];
  MarkdownOverlay add(String text, int start) {
    if (text.length > 65536 || start < 0) {
      throw ArgumentError(
        'Markdown presentation requires bounded source blocks',
      );
    }
    final runs = <EpubRun>[],
        syntax = <SourceRange>[],
        images = <MarkdownImageRef>[],
        blocks = <MarkdownBlock>[];
    var cellCount = 0;
    void hide(int a, int b) {
      if (a < b) syntax.add(SourceRange(start + a, start + b));
    }

    void style(int a, int b, EpubStyle value) {
      if (a < b) runs.add(EpubRun(start + a, start + b, value));
    }

    var offset = 0;
    while (offset < text.length) {
      final newline = text.indexOf('\n', offset);
      final end = newline < 0 ? text.length : newline;
      final line = text.substring(offset, end).replaceFirst(RegExp(r'\r$'), '');
      final fence = !_continuedLine
          ? RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$').firstMatch(line)
          : null;
      if (fence != null) {
        _tableId = _candidateId = null;
        final marker = fence[1]!;
        if (_fence == null &&
            !(marker.startsWith('`') && fence[2]!.contains('`'))) {
          _fence = marker[0];
          _fenceLength = marker.length;
          hide(offset, end);
        } else if (_fence == marker[0] &&
            marker.length >= _fenceLength &&
            fence[2]!.trim().isEmpty) {
          _fence = null;
          hide(offset, end);
        }
      } else if (_fence == null) {
        var content = offset;
        if (_continuedLine || line.isEmpty) _tableId = _candidateId = null;
        if (!_continuedLine && line.isNotEmpty) {
          var prefix = 0, depth = 0;
          while (depth < 32) {
            final quote = RegExp(r'^ {0,3}>[ \t]?')
                .firstMatch(line.substring(prefix));
            if (quote == null) break;
            prefix += quote.end;
            depth++;
          }
          final item = RegExp(r'^([ \t]*)([-+*]|[0-9]{1,9}[.)])[ \t]+')
              .firstMatch(line.substring(prefix));
          if (item != null) {
            final marker = item[2]!;
            final indent = (item[1]!.replaceAll('\t', '    ').length ~/ 2)
                .clamp(0, 32);
            prefix += item.end;
            blocks.add(
              MarkdownBlock(
                start + offset,
                start + end,
                'list',
                depth: indent,
                quoteDepth: depth,
                marker: RegExp(r'^[0-9]').hasMatch(marker) ? marker : '•',
              ),
            );
          } else if (depth > 0) {
            blocks.add(
              MarkdownBlock(start + offset, start + end, 'quote', depth: depth),
            );
          }
          if (prefix > 0) {
            hide(offset, offset + prefix);
            content += prefix;
            _tableId = _candidateId = null;
          } else {
            final cells = _markdownCells(line, start + offset);
            final delimiter =
                cells != null &&
                cells.every(
                  (cell) => RegExp(r'^:?-{3,}:?$').hasMatch(
                    text.substring(cell.start - start, cell.end - start),
                  ),
                );
            if (cells != null &&
                cells.isNotEmpty &&
                cellCount + cells.length <= 4096) {
              cellCount += cells.length;
              if (delimiter &&
                  _candidateId != null &&
                  _candidateColumns == cells.length) {
                _tableId = _candidateId;
                _tableRow = 0;
                _tableAlignments = [
                  for (final cell in cells)
                    text[cell.start - start] == ':'
                        ? text[cell.end - start - 1] == ':'
                              ? 'center'
                              : 'left'
                        : text[cell.end - start - 1] == ':'
                        ? 'right'
                        : 'left',
                ];
                blocks.add(
                  MarkdownBlock(
                    start + offset,
                    start + end,
                    'tableSeparator',
                    tableId: _tableId,
                    alignments: _tableAlignments,
                  ),
                );
                _candidateId = null;
              } else if (_tableId != null) {
                blocks.add(
                  MarkdownBlock(
                    start + offset,
                    start + end,
                    'tableRow',
                    tableId: _tableId,
                    row: ++_tableRow,
                    cells: cells,
                    alignments: _tableAlignments,
                  ),
                );
              } else {
                _tableId = null;
                _candidateId = start + offset;
                _candidateColumns = cells.length;
                blocks.add(
                  MarkdownBlock(
                    start + offset,
                    start + end,
                    'tableRow',
                    tableId: _candidateId,
                    header: true,
                    confirmed: false,
                    cells: cells,
                  ),
                );
              }
            } else {
              _tableId = _candidateId = null;
            }
          }
        }
        final heading = !_continuedLine
            ? RegExp(r'^ {0,3}(#{1,6})(?:[ \t]+|$)').firstMatch(line)
            : null;
        if (heading != null) {
          hide(offset, offset + heading.end);
          content += heading.end;
          style(
            offset,
            end,
            EpubStyle(
              scale: [2.0, 1.6, 1.35, 1.2, 1.1, 1.0][heading[1]!.length - 1],
              bold: true,
            ),
          );
          final closing = RegExp(r'[ \t]+#+[ \t]*$').firstMatch(line);
          if (closing != null && offset + closing.start >= content) {
            hide(offset + closing.start, end);
          }
        }
        final protected = <SourceRange>[];
        // Explicitly paired inline-code delimiters protect their contents from
        // emphasis, links and image interpretation. Mismatched runs stay text.
        for (final match in RegExp(
          r'(`+)([^`\n]+)\1(?!`)',
        ).allMatches(text.substring(content, end))) {
          final a = content + match.start,
              b = content + match.end,
              n = match[1]!.length;
          protected.add(SourceRange(a, b));
          hide(a, a + n);
          hide(b - n, b);
        }
        bool available(int a, int b) =>
            !protected.any((r) => r.start < b && r.end > a);
        for (final match in RegExp(
          r'\\([\\`*_{}\[\]()#+.!>|-])',
        ).allMatches(text.substring(content, end))) {
          final a = content + match.start;
          if (available(a, a + match.group(0)!.length)) hide(a, a + 1);
        }
        // References remain explicit metadata; no file or network access occurs
        // in this parser. Only the resource collector may supply local bytes.
        for (final match in RegExp(
          r'(!?)\[([^\]\n]*)\]\((<[^>\n]+>|[^\s()]+)(?:[ \t]+["\x27][^\n]*["\x27])?\)',
        ).allMatches(text.substring(content, end))) {
          final a = content + match.start, b = content + match.end;
          if (!available(a, b)) continue;
          protected.add(SourceRange(a, b));
          var target = match[3]!;
          if (target.startsWith('<')) {
            target = target.substring(1, target.length - 1);
          }
          if (match[1] == '!') {
            images.add(
              MarkdownImageRef(start + a, start + b, target, match[2]!),
            );
          } else {
            hide(a, a + 1);
            hide(a + 1 + match[2]!.length, b);
            style(
              a + 1,
              a + 1 + match[2]!.length,
              const EpubStyle(underline: true),
            );
          }
        }
        for (final delimiter in ['**', '__', '*', '_']) {
          final escaped = RegExp.escape(delimiter), n = delimiter.length;
          final pattern = RegExp('$escaped(\\S(?:[^\\n]*?\\S)?)$escaped');
          final gaps = subtractRanges([SourceRange(content, end)], protected);
          for (final gap in gaps) {
            for (final match in pattern.allMatches(
              text.substring(gap.start, gap.end),
            )) {
              final a = gap.start + match.start, b = gap.start + match.end;
              if (a > 0 && text[a - 1] == '\\') continue;
              // A single delimiter must not consume either half of a double run.
              if (n == 1 &&
                  ((a > content && text[a - 1] == delimiter) ||
                      (a + 1 < end && text[a + 1] == delimiter))) {
                continue;
              }
              hide(a, a + n);
              hide(b - n, b);
              style(a + n, b - n, EpubStyle(bold: n == 2, italic: n == 1));
              protected.add(SourceRange(a, b));
            }
          }
        }
      }
      _continuedLine = newline < 0;
      offset = newline < 0 ? text.length : newline + 1;
    }
    runs.sort((a, b) => a.start.compareTo(b.start));
    syntax.sort((a, b) => a.start.compareTo(b.start));
    return MarkdownOverlay(runs, syntax, images, blocks: blocks);
  }
}

/// Escaped pipes and pipes inside paired inline-code runs are ordinary text.
/// Empty cells have valid zero-length ranges and never invent source content.
List<SourceRange>? _markdownCells(String line, int start) {
  final pipes = <int>[];
  var escaped = false, ticks = 0;
  for (var i = 0; i < line.length; i++) {
    final c = line[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (c == '\\') {
      escaped = true;
      continue;
    }
    if (c == '`') {
      var end = i + 1;
      while (end < line.length && line[end] == '`') {
        end++;
      }
      final count = end - i;
      if (ticks == 0) {
        ticks = count;
      } else if (ticks == count) {
        ticks = 0;
      }
      i = end - 1;
    } else if (c == '|' && ticks == 0) {
      pipes.add(i);
    }
  }
  if (pipes.isEmpty) return null;
  final boundaries = [-1, ...pipes, line.length];
  final result = <SourceRange>[];
  for (var i = 0; i + 1 < boundaries.length; i++) {
    var a = boundaries[i] + 1, b = boundaries[i + 1];
    while (a < b && (line[a] == ' ' || line[a] == '\t')) {
      a++;
    }
    while (b > a && (line[b - 1] == ' ' || line[b - 1] == '\t')) {
      b--;
    }
    if ((i == 0 || i + 2 == boundaries.length) && a == b) continue;
    result.add(SourceRange(start + a, start + b));
  }
  return result.isEmpty ? null : result;
}
