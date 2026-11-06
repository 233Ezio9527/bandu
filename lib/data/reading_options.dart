import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/local_font.dart';

class ReadingOptions {
  const ReadingOptions({
    this.font = 'sans',
    this.lineHeight = 1.8,
    this.paragraphGap = .8,
    this.margin = 24,
    this.hideUnreadTitles = false,
    this.firstLineIndent = -1,
    this.foreground,
    this.background,
  });
  final String font;
  final bool hideUnreadTitles;

  /// -1 preserves publication indentation. Colors are optional opaque ARGB.
  final int firstLineIndent;
  final int? foreground, background;
  final double lineHeight, paragraphGap, margin;
  String? get family => switch (font) {
    'sans' =>
      defaultTargetPlatform == TargetPlatform.windows
          ? 'Microsoft YaHei'
          : 'sans-serif',
    'serif' =>
      defaultTargetPlatform == TargetPlatform.windows ? 'SimSun' : 'serif',
    _ => isLocalFont(font) ? localFontFamily(font) : null,
  };
  List<String> get fallbacks => const [
    'Noto Sans CJK SC',
    'Microsoft YaHei',
    'Segoe UI Emoji',
    'Noto Color Emoji',
  ];
  Map<String, Object> toJson() => {
    'font': font,
    'lineHeight': lineHeight,
    'paragraphGap': paragraphGap,
    'margin': margin,
    'hideUnreadTitles': hideUnreadTitles,
    'firstLineIndent': firstLineIndent,
    // Explicit zero clears an earlier override when options are merged. Stored
    // option maps remain non-nullable for the existing cross-feature merger.
    'foreground': foreground ?? 0,
    'background': background ?? 0,
  };
  factory ReadingOptions.decode(String value) {
    final j = jsonDecode(value) as Map;
    final result = ReadingOptions(
      font: j['font'] as String? ?? 'sans',
      lineHeight: (j['lineHeight'] as num?)?.toDouble() ?? 1.8,
      paragraphGap: (j['paragraphGap'] as num?)?.toDouble() ?? .8,
      margin: (j['margin'] as num?)?.toDouble() ?? 24,
      hideUnreadTitles: j['hideUnreadTitles'] as bool? ?? false,
      firstLineIndent: j['firstLineIndent'] as int? ?? -1,
      foreground: j['foreground'] == 0 ? null : j['foreground'] as int?,
      background: j['background'] == 0 ? null : j['background'] as int?,
    );
    result.validate();
    return result;
  }
  void validate() {
    if ((!['sans', 'serif', 'system'].contains(font) && !isLocalFont(font)) ||
        firstLineIndent < -1 ||
        firstLineIndent > 4 ||
        (foreground == null) != (background == null) ||
        [foreground, background].any(
          (value) =>
              value != null && (value < 0xff000000 || value > 0xffffffff),
        ) ||
        !lineHeight.isFinite ||
        lineHeight < 1.2 ||
        lineHeight > 2.6 ||
        !paragraphGap.isFinite ||
        paragraphGap < 0 ||
        paragraphGap > 2 ||
        !margin.isFinite ||
        margin < 8 ||
        margin > 64) {
      throw ArgumentError('排版设置超出可用范围');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is ReadingOptions &&
      font == other.font &&
      hideUnreadTitles == other.hideUnreadTitles &&
      firstLineIndent == other.firstLineIndent &&
      foreground == other.foreground &&
      background == other.background &&
      lineHeight == other.lineHeight &&
      paragraphGap == other.paragraphGap &&
      margin == other.margin;
  @override
  int get hashCode => Object.hash(
    font,
    lineHeight,
    paragraphGap,
    margin,
    hideUnreadTitles,
    firstLineIndent,
    foreground,
    background,
  );
}
