import 'dart:convert';
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart';

import 'read_scope.dart';

class TextFilterRule {
  const TextFilterRule(
    this.text, {
    this.enabled = true,
    this.caseSensitive = true,
    this.ignoreWhitespace = true,
  });
  final String text;
  final bool enabled, caseSensitive, ignoreWhitespace;
  TextFilterRule copyWith({
    String? text,
    bool? enabled,
    bool? caseSensitive,
    bool? ignoreWhitespace,
  }) => TextFilterRule(
    text ?? this.text,
    enabled: enabled ?? this.enabled,
    caseSensitive: caseSensitive ?? this.caseSensitive,
    ignoreWhitespace: ignoreWhitespace ?? this.ignoreWhitespace,
  );
  Map<String, Object> toJson() => {
    'text': text,
    'enabled': enabled,
    'caseSensitive': caseSensitive,
    'ignoreWhitespace': ignoreWhitespace,
  };
  factory TextFilterRule.fromJson(Map<dynamic, dynamic> j) => TextFilterRule(
    j['text'] as String,
    enabled: j['enabled'] as bool? ?? true,
    caseSensitive: j['caseSensitive'] as bool? ?? true,
    ignoreWhitespace: j['ignoreWhitespace'] as bool? ?? true,
  );
}

bool _space(int c) =>
    c >= 9 && c <= 13 ||
    c == 32 ||
    c == 0x85 ||
    c == 0xa0 ||
    c == 0x1680 ||
    c >= 0x2000 && c <= 0x200a ||
    c == 0x2028 ||
    c == 0x2029 ||
    c == 0x202f ||
    c == 0x205f ||
    c == 0x3000 ||
    c == 0xfeff;
int _fold(int c) => c >= 65 && c <= 90 ? c + 32 : c;
String _normalize(String s, bool insensitive, bool whitespace) =>
    String.fromCharCodes([
      for (final c in s.codeUnits)
        if (!whitespace || !_space(c)) insensitive ? _fold(c) : c,
    ]);

class TextFilterPolicy {
  TextFilterPolicy(List<TextFilterRule> input)
    : rules = List.unmodifiable(input) {
    if (input.length > 128 ||
        input.fold<int>(0, (n, r) => n + r.text.length) > 16384) {
      throw ArgumentError('最多 128 条规则，合计最多 16384 个 UTF-16 单元');
    }
    final seen = <String>{}, active = <String>[];
    final groups = <(bool, bool), List<(String, int)>>{};
    for (var ruleIndex = 0; ruleIndex < input.length; ruleIndex++) {
      final r = input[ruleIndex];
      if (r.text.trim().isEmpty ||
          r.text.length > 2048 ||
          !seen.add(
            jsonEncode([r.text, r.caseSensitive, r.ignoreWhitespace]),
          )) {
        throw ArgumentError('规则不能为空或重复，每条最多 2048 个 UTF-16 单元');
      }
      _validateUnicode(r.text);
      final normalized = _normalize(
        r.text,
        !r.caseSensitive,
        r.ignoreWhitespace,
      );
      if (normalized.isEmpty) {
        throw ArgumentError('规则不能只包含空白');
      }
      if (!r.enabled) {
        continue;
      }
      active.add(jsonEncode([r.text, r.caseSensitive, r.ignoreWhitespace]));
      (groups[(!r.caseSensitive, r.ignoreWhitespace)] ??= []).add((
        normalized,
        ruleIndex,
      ));
    }
    active.sort();
    version = active.isEmpty
        ? ''
        : sha256.convert(utf8.encode(jsonEncode(active))).toString();
    _groups = [
      for (final e in groups.entries)
        _LiteralGroup(e.value, insensitive: e.key.$1, whitespace: e.key.$2),
    ];
    // A candidate match, like a selectable source range, is bounded to 32768
    // UTF-16 units. This also bounds whitespace-tolerant neighbour reads.
    maxLength = _groups.fold<int>(
      0,
      (n, g) => g.sourceSpan > n ? g.sourceSpan : n,
    );
  }
  final List<TextFilterRule> rules;
  late final String version;
  late final int maxLength;
  late final List<_LiteralGroup> _groups;
  bool get active => version.isNotEmpty;
  List<SourceRange> hidden(String text, {int start = 0}) {
    if (!active || text.isEmpty) {
      return const [];
    }
    final changes = Int32List(text.length + 1);
    for (final group in _groups) {
      group.mark(text, changes);
    }
    final result = <SourceRange>[];
    var cursor = 0, coverage = 0;
    int? from;
    for (final g in text.characters) {
      final end = cursor + g.length;
      var matched = false;
      for (var i = cursor; i < end; i++) {
        coverage += changes[i];
        if (coverage > 0) {
          matched = true;
        }
      }
      if (matched) {
        from ??= cursor;
      } else if (from != null) {
        result.add(SourceRange(start + from, start + cursor));
        from = null;
      }
      cursor = end;
    }
    if (from != null) {
      result.add(SourceRange(start + from, start + text.length));
    }
    return result;
  }

  String redact(String text) => removeHidden(text, 0, hidden(text));
}

class _LiteralGroup {
  _LiteralGroup(
    List<(String, int)> words, {
    required this.insensitive,
    required this.whitespace,
  }) {
    for (final item in words) {
      final word = item.$1;
      if (word.length > maxPattern) {
        maxPattern = word.length;
      }
      var state = 0;
      for (final c in word.codeUnits) {
        var child = edges[state][c];
        if (child == null) {
          child = edges.length;
          edges[state][c] = child;
          edges.add({});
          fail.add(0);
          longest.add(0);
          depth.add(depth[state] + 1);
        }
        state = child;
      }
      terminals.add((state, item.$2));
      (outputs[state] ??= []).add(item.$2);
      if (word.length > longest[state]) {
        longest[state] = word.length;
      }
    }
    final queue = <int>[...edges[0].values];
    var head = 0;
    while (head < queue.length) {
      final parent = queue[head++];
      for (final e in edges[parent].entries) {
        var fallback = fail[parent];
        while (fallback != 0 && !edges[fallback].containsKey(e.key)) {
          fallback = fail[fallback];
        }
        fail[e.value] = edges[fallback][e.key] ?? 0;
        if (longest[fail[e.value]] > longest[e.value]) {
          longest[e.value] = longest[fail[e.value]];
        }
        queue.add(e.value);
      }
    }
    order = queue;
    for (final node in queue) {
      final f = fail[node];
      outputLinks[node] = outputs.containsKey(f) ? f : (outputLinks[f] ?? 0);
    }
  }
  final terminals = <(int, int)>[];
  final outputs = <int, List<int>>{}, outputLinks = <int, int>{};
  late final List<int> order;
  final bool insensitive, whitespace;
  final edges = <Map<int, int>>[{}],
      fail = <int>[0],
      longest = <int>[0],
      depth = <int>[0];
  int maxPattern = 0;
  int get sourceSpan => whitespace && maxPattern > 1 ? 32768 : maxPattern;
  void mark(String text, Int32List changes) {
    final positions = Int32List(maxPattern);
    var state = 0, processed = 0;
    for (var i = 0; i < text.length; i++) {
      var c = text.codeUnitAt(i);
      if (whitespace && _space(c)) {
        continue;
      }
      if (insensitive) {
        c = _fold(c);
      }
      positions[processed % maxPattern] = i;
      processed++;
      while (state != 0 && !edges[state].containsKey(c)) {
        state = fail[state];
      }
      state = edges[state][c] ?? 0;
      while (state != 0 &&
          i - positions[(processed - depth[state]) % maxPattern] + 1 > 32768) {
        state = fail[state];
      }
      final length = longest[state];
      if (length > 0) {
        changes[positions[(processed - length) % maxPattern]]++;
        changes[i + 1]--;
      }
    }
  }
}

class FilterOccurrence {
  const FilterOccurrence(this.rule, this.start, this.end);
  final int rule, start, end;
  Map<String, int> toJson() => {'rule': rule, 'start': start, 'end': end};
}

class FilterStatistics {
  const FilterStatistics(this.counts, this.examples);
  final List<int> counts;
  final List<FilterOccurrence> examples;
}

/// Counts overlapping literal occurrences across arbitrary input batches.
/// Visiting automaton states and folding along failure links counts every
/// pattern without enumerating millions of contained/overlapping matches.
class TextFilterCounter {
  TextFilterCounter(List<TextFilterRule> rules) {
    final policy = TextFilterPolicy(rules);
    _ruleCount = rules.length;
    _counters = [for (final group in policy._groups) _GroupCounter(group)];
  }
  late final int _ruleCount;
  late final List<_GroupCounter> _counters;
  int _cursor = 0;
  void add(int start, String text) {
    if (start != _cursor) {
      throw StateError('过滤预览原文不连续');
    }
    for (final counter in _counters) {
      counter.add(start, text);
    }
    _cursor = start + text.length;
  }

  FilterStatistics finish() {
    final counts = List<int>.filled(_ruleCount, 0),
        examples = <FilterOccurrence>[];
    for (final counter in _counters) {
      final totals = Int64List.fromList(counter.visits);
      for (final node in counter.group.order.reversed) {
        totals[counter.group.fail[node]] += totals[node];
      }
      for (final entry in counter.group.terminals) {
        counts[entry.$2] = totals[entry.$1];
      }
      examples.addAll(counter.examples);
    }
    examples.sort((a, b) => a.start.compareTo(b.start));
    return FilterStatistics(counts, examples);
  }
}

class _GroupCounter {
  _GroupCounter(this.group)
    : visits = Int64List(group.edges.length),
      positions = Int64List(group.maxPattern);
  final _LiteralGroup group;
  final Int64List visits, positions;
  final examples = <FilterOccurrence>[];
  int state = 0, processed = 0;
  void add(int start, String text) {
    for (var i = 0; i < text.length; i++) {
      var c = text.codeUnitAt(i);
      if (group.whitespace && _space(c)) {
        continue;
      }
      if (group.insensitive) {
        c = _fold(c);
      }
      final raw = start + i;
      positions[processed % group.maxPattern] = raw;
      processed++;
      while (state != 0 && !group.edges[state].containsKey(c)) {
        state = group.fail[state];
      }
      state = group.edges[state][c] ?? 0;
      while (state != 0 &&
          raw -
                  positions[(processed - group.depth[state]) %
                      group.maxPattern] +
                  1 >
              32768) {
        state = group.fail[state];
      }
      visits[state]++;
      if (examples.length >= 20) {
        continue;
      }
      var node = group.outputs.containsKey(state)
          ? state
          : (group.outputLinks[state] ?? 0);
      while (node != 0 && examples.length < 20) {
        for (final id in group.outputs[node]!) {
          if (examples.length >= 20) {
            break;
          }
          examples.add(
            FilterOccurrence(
              id,
              positions[(processed - group.depth[node]) % group.maxPattern],
              raw + 1,
            ),
          );
        }
        node = group.outputLinks[node] ?? 0;
      }
    }
  }
}

void _validateUnicode(String text) {
  for (var i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c >= 0xd800 && c <= 0xdbff) {
      if (i + 1 >= text.length ||
          text.codeUnitAt(i + 1) < 0xdc00 ||
          text.codeUnitAt(i + 1) > 0xdfff) {
        throw ArgumentError('过滤文本包含不完整的 Unicode 字符');
      }
      i++;
    } else if (c >= 0xdc00 && c <= 0xdfff) {
      throw ArgumentError('过滤文本包含不完整的 Unicode 字符');
    }
  }
}

String removeHidden(String text, int start, List<SourceRange> ranges) {
  if (ranges.isEmpty) {
    return text;
  }
  final out = StringBuffer();
  var cursor = 0;
  for (final range in ranges) {
    final a = (range.start - start).clamp(0, text.length),
        z = (range.end - start).clamp(0, text.length);
    if (z <= cursor) {
      continue;
    }
    if (a > cursor) {
      out.write(text.substring(cursor, a));
    }
    cursor = z;
  }
  out.write(text.substring(cursor));
  return out.toString();
}

String maskHidden(String text, int start, List<SourceRange> ranges) {
  if (ranges.isEmpty) {
    return text;
  }
  final out = StringBuffer();
  var cursor = 0;
  for (final range in ranges) {
    final a = (range.start - start).clamp(0, text.length),
        z = (range.end - start).clamp(0, text.length);
    if (z <= cursor) {
      continue;
    }
    if (a > cursor) {
      out.write(text.substring(cursor, a));
    }
    final from = a > cursor ? a : cursor;
    out.write('\u200b' * (z - from));
    cursor = z;
  }
  out.write(text.substring(cursor));
  return out.toString();
}
