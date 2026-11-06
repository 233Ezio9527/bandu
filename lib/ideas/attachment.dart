import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../ai/models.dart';
import '../core/text_blocks.dart';

typedef IdeaLegacyContext = ({int? explanationId, String excerpt});

/// A bounded context snapshot; its identity never grants permission to read or
/// send the referenced source. Display and generation must check it separately.
class IdeaAttachment {
  const IdeaAttachment({
    required this.key,
    required this.kind,
    required this.bookId,
    required this.start,
    required this.end,
    required this.text,
    required this.sourceHash,
    this.filterVersion = '',
    this.explanationId,
  });
  final String key, kind, text, sourceHash, filterVersion;
  final int bookId, start, end;
  final int? explanationId;

  static String newKey() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static String hash(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  factory IdeaAttachment.original(
    SourceSelection source, {
    String filterVersion = '',
  }) {
    final value = IdeaAttachment(
      key: newKey(),
      kind: 'original',
      bookId: source.bookId,
      start: source.start,
      end: source.end,
      text: source.displayText,
      sourceHash: hash(source.text),
      filterVersion: filterVersion,
    );
    value.validate();
    return value;
  }

  factory IdeaAttachment.ai(
    AiExplanation origin,
    String excerpt, {
    String filterVersion = '',
  }) {
    final value = IdeaAttachment(
      key: newKey(),
      kind: 'ai',
      bookId: origin.source.bookId,
      start: origin.source.start,
      end: origin.source.end,
      text: excerpt,
      sourceHash: hash(origin.source.text),
      filterVersion: filterVersion,
      explanationId: origin.id,
    );
    value.validate();
    return value;
  }

  void validate({int? ownerBookId}) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(key) ||
        (kind != 'original' && kind != 'ai') ||
        bookId <= 0 ||
        ownerBookId != null && ownerBookId != bookId ||
        start < 0 ||
        end < start ||
        kind == 'original' && end == start ||
        kind == 'original' && end - start > 32768 ||
        text.trim().isEmpty ||
        text.length > 8000 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(sourceHash) ||
        filterVersion.length > 256 ||
        (kind == 'original'
            ? explanationId != null
            : explanationId == null || explanationId! <= 0)) {
      throw StateError('附带上下文格式无效；单项最多 8000 字符，原文范围最多 32768 个 UTF-16 单元');
    }
  }

  Map<String, Object?> toJson() => {
    'key': key,
    'kind': kind,
    'book': bookId,
    'start': start,
    'end': end,
    'text': text,
    'sourceHash': sourceHash,
    'filterVersion': filterVersion,
    if (explanationId != null) 'explanation': explanationId,
  };

  factory IdeaAttachment.fromJson(Object? raw) {
    if (raw is! Map ||
        raw['key'] is! String ||
        raw['kind'] is! String ||
        raw['book'] is! int ||
        raw['start'] is! int ||
        raw['end'] is! int ||
        raw['text'] is! String ||
        raw['sourceHash'] is! String ||
        raw['filterVersion'] != null && raw['filterVersion'] is! String ||
        raw['explanation'] != null && raw['explanation'] is! int) {
      throw StateError('附带上下文快照格式无效');
    }
    final value = IdeaAttachment(
      key: raw['key'] as String,
      kind: raw['kind'] as String,
      bookId: raw['book'] as int,
      start: raw['start'] as int,
      end: raw['end'] as int,
      text: raw['text'] as String,
      sourceHash: raw['sourceHash'] as String,
      filterVersion: raw['filterVersion'] as String? ?? '',
      explanationId: raw['explanation'] as int?,
    );
    value.validate();
    return value;
  }

  static List<IdeaAttachment> decode(
    Object? value, {
    int? ownerBookId,
    bool hasLegacy = false,
    int legacyUnits = 0,
  }) {
    if (value == null) return const [];
    if (value is String) {
      if (value.length > 100000) throw StateError('附带上下文超过存储上限');
      value = jsonDecode(value);
    }
    if (value is! List || value.length + (hasLegacy ? 1 : 0) > 8) {
      throw StateError('每个点子最多附带八个上下文项');
    }
    final result = value.map(IdeaAttachment.fromJson).toList(growable: false),
        seen = <String>{};
    var units = legacyUnits;
    for (final item in result) {
      item.validate(ownerBookId: ownerBookId);
      if (!seen.add(item.key)) throw StateError('上下文身份重复');
      units += item.text.length;
    }
    if (units > 24000) throw StateError('附加上下文合计最多 24000 字符');
    return List.unmodifiable(result);
  }
}
