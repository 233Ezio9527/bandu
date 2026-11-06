import 'dart:math' as math;

import 'package:characters/characters.dart';
import 'package:drift/drift.dart' show Variable;

import '../core/text_blocks.dart';
import 'reader_store.dart';

const sentenceCompletionExtraUnits = 512;

/// Ordinary screen explanation may finish only its last sentence. Strict mode
/// performs no extra read. Never crosses a chapter, paragraph, hidden range or
/// the existing selection cap, and never returns a second unfinished fragment.
Future<SourceSelection> completeVisibleSentence(
  ReaderStore store,
  SourceSelection visible, {
  required bool strict,
}) async {
  if (strict || visible.text.isEmpty || _endsSentence(visible.text)) {
    return visible;
  }
  final budget = math.min(
    sentenceCompletionExtraUnits,
    32768 - visible.text.length,
  );
  if (budget <= 0) return visible;
  await store.requireAiOriginalAllowed(visible.bookId);
  final book = await store
      .customSelect(
        'SELECT units FROM books WHERE id=?',
        variables: [Variable(visible.bookId)],
      )
      .getSingle();
  var limit = math.min(book.read<int>('units'), visible.end + budget);
  final chapter = await store.chapterAt(visible.bookId, visible.end - 1);
  if (chapter != null) limit = math.min(limit, chapter.end);
  if (limit <= visible.end) return visible;
  final hidden = await store.filterRanges(visible.bookId, visible.end, limit);
  for (final range in hidden) {
    if (range.start < limit && range.end > visible.end) {
      limit = math.min(limit, math.max(visible.end, range.start));
    }
  }
  if (limit <= visible.end) return visible;
  final tail = await store.selection(visible.bookId, visible.end, limit);
  final extra = _sentenceEnd(tail.text);
  if (extra == null) return visible;
  // Re-read the full canonical range and its current filter policy. An async
  // rule change can hide the proposed suffix, in which case retain the screen.
  final completed = await store.selection(
    visible.bookId,
    visible.start,
    visible.end + extra,
  );
  if (completed.text.substring(0, visible.text.length) != visible.text ||
      completed.hidden.any(
        (range) => range.end > visible.end && range.start < completed.end,
      )) {
    return visible;
  }
  return completed;
}

const _terminals = {'。', '！', '？', '!', '?', '.', '…'};
const _closers = {'"', "'", '”', '’', '」', '』', '》', '）', ')', ']', '】', '»'};

bool _endsSentence(String text) {
  final chars = text.trimRight().characters.toList();
  while (chars.isNotEmpty && _closers.contains(chars.last)) {
    chars.removeLast();
  }
  return chars.isNotEmpty && _terminals.contains(chars.last);
}

int? _sentenceEnd(String text) {
  var units = 0;
  var ended = false;
  var closers = 0;
  for (final char in text.characters) {
    if (ended) {
      if (!_closers.contains(char) || closers++ >= 16) break;
      units += char.length;
      continue;
    }
    if (char.contains('\n') ||
        char.contains('\r') ||
        char == '\u2028' ||
        char == '\u2029') {
      return null;
    }
    units += char.length;
    ended = _terminals.contains(char);
  }
  return ended ? units : null;
}
