import 'dart:convert';

import '../ai/models.dart';

/// Frozen per-source policy, independent of the book charged for the request.
class IdeaSourceBook {
  const IdeaSourceBook(this.bookId, this.settings, this.filterVersion);
  final int bookId;
  final CompanionSettings settings;
  final String filterVersion;
  Map<String, Object?> toJson() => {
    'book': bookId,
    'settings': settings.toJson(),
    'filterVersion': filterVersion,
  };
}

Map<int, IdeaSourceBook> crossBookScope(Map snapshot, int owner) {
  if (snapshot['crossBook'] != true) {
    if (snapshot['crossBook'] != null && snapshot['crossBook'] != false ||
        snapshot['sourceBooks'] != null) {
      throw StateError('跨书总结来源标记无效');
    }
    return const {};
  }
  final raw = snapshot['sourceBooks'];
  if (raw is! List || raw.isEmpty || raw.length > 20) {
    throw StateError('跨书总结缺少各书设置');
  }
  final result = <int, IdeaSourceBook>{};
  for (final item in raw) {
    if (item is! Map ||
        item['book'] is! int ||
        (item['book'] as int) <= 0 ||
        item['settings'] is! Map<String, dynamic> ||
        item['filterVersion'] is! String ||
        (item['filterVersion'] as String).length > 256 ||
        result.containsKey(item['book'])) {
      throw StateError('跨书总结的来源设置无效');
    }
    final encoded = jsonEncode(item['settings']);
    if (encoded.length > 64000) throw StateError('来源设置过长');
    final settings = CompanionSettings.decode(encoded);
    // Decoders retain compatibility defaults; snapshots must be fully explicit.
    if (jsonEncode(settings.toJson()) != encoded) {
      throw StateError('跨书总结的来源设置不完整');
    }
    final id = item['book'] as int;
    result[id] = IdeaSourceBook(id, settings, item['filterVersion'] as String);
  }
  if (!result.containsKey(owner)) throw StateError('总结用量必须归属一本来源书');
  return result;
}

String sourceBooksIdentity(Iterable<IdeaSourceBook> books) {
  final sorted = books.toList()..sort((a, b) => a.bookId.compareTo(b.bookId));
  return jsonEncode(sorted.map((book) => book.toJson()).toList());
}
