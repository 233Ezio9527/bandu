import 'package:characters/characters.dart';

import 'text_blocks.dart';
import 'material_evidence.dart';

/// Space-separated CJK bigrams and Latin words for SQLite's unicode61 tokenizer.
/// Queries never accept FTS operators from the user's text.
List<String> recallTerms(String text, {int? limit}) {
  const ignored = {
    '这个',
    '那个',
    '什么',
    '怎么',
    '为何',
    '为什么',
    '是谁',
    '之前',
    '前文',
    '回顾',
    '人物',
    '原文',
    '选文',
    '解释',
    '一下',
    '我们',
    '他们',
    '不是',
    '一个',
    '可以',
    '已经',
    '没有',
    '但是',
    '所以',
    '时候',
    '自己',
    '知道',
    '因为',
    '然后',
    '这样',
    '就是',
    '的时',
    '了吗',
    '的是',
  };
  final result = <String>{};
  String? previous;
  final latin = StringBuffer();
  void flush() {
    final word = latin.toString().toLowerCase();
    if (word.length >= 2 && word.length <= 40) result.add(word);
    latin.clear();
  }

  for (final rune in text.runes) {
    final cjk =
        (rune >= 0x3400 && rune <= 0x9fff) ||
        (rune >= 0xf900 && rune <= 0xfaff) ||
        (rune >= 0x20000 && rune <= 0x323af);
    if (cjk) {
      flush();
      final current = String.fromCharCode(rune);
      if (previous != null && !ignored.contains(previous + current)) {
        result.add(previous + current);
      }
      previous = current;
    } else {
      previous = null;
      if ((rune >= 65 && rune <= 90) ||
          (rune >= 97 && rune <= 122) ||
          (rune >= 48 && rune <= 57)) {
        latin.writeCharCode(rune);
      } else {
        flush();
      }
    }
    if (limit != null && result.length >= limit) break;
  }
  flush();
  return limit == null ? result.toList() : result.take(limit).toList();
}

Iterable<SourceSelection> recallSegments(
  int bookId,
  int start,
  String text,
) sync* {
  final offsets = <int>[0];
  for (final character in text.characters) {
    offsets.add(offsets.last + character.length);
  }
  var a = 0;
  while (a < offsets.length - 1) {
    var z = a + 1;
    while (z + 1 < offsets.length && offsets[z + 1] - offsets[a] <= 512) {
      z++;
    }
    if (offsets[z] - offsets[a] <= 2048) {
      yield SourceSelection(
        bookId,
        start + offsets[a],
        start + offsets[z],
        text.substring(offsets[a], offsets[z]),
      );
    }
    if (z == offsets.length - 1) break;
    a = (z - 24).clamp(a + 1, z);
  }
}

class RecallAccess {
  const RecallAccess({
    required this.bookId,
    required this.position,
    required this.historical,
  });
  final int bookId, position;
  final bool historical;
}

class RecallResults {
  const RecallResults(
    this.sources, {
    this.searched = true,
    this.materials = const [],
  });
  final List<SourceSelection> sources;
  final bool searched;
  final List<MaterialEvidence> materials;
}
