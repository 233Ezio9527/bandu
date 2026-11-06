class ComicReadingOptions {
  const ComicReadingOptions({
    this.mode = 'paged',
    this.fit = 'page',
    this.reverse = false,
    this.rtl = false,
    this.coverSingle = true,
  });
  factory ComicReadingOptions.defaults({required bool android}) => android
      ? const ComicReadingOptions(mode: 'scroll', fit: 'width')
      : const ComicReadingOptions();
  final String mode, fit;
  final bool reverse, rtl, coverSingle;
  ComicReadingOptions copyWith({
    String? mode,
    String? fit,
    bool? reverse,
    bool? rtl,
    bool? coverSingle,
  }) => ComicReadingOptions(
    mode: mode ?? this.mode,
    fit: fit ?? this.fit,
    reverse: reverse ?? this.reverse,
    rtl: rtl ?? this.rtl,
    coverSingle: coverSingle ?? this.coverSingle,
  );
  Map<String, Object> toJson() => {
    'mode': mode,
    'fit': fit,
    'reverse': reverse,
    'rtl': rtl,
    'coverSingle': coverSingle,
  };
  factory ComicReadingOptions.fromJson(
    Map<dynamic, dynamic> value, {
    required bool android,
  }) {
    final fallback = ComicReadingOptions.defaults(android: android);
    final result = ComicReadingOptions(
      mode: value['mode'] as String? ?? fallback.mode,
      fit: value['fit'] as String? ?? fallback.fit,
      reverse: value['reverse'] as bool? ?? false,
      rtl: value['rtl'] as bool? ?? false,
      coverSingle: value['coverSingle'] as bool? ?? true,
    );
    result.validate();
    return result;
  }
  void validate() {
    if (!['paged', 'scroll', 'spread'].contains(mode) ||
        !['page', 'width'].contains(fit)) {
      throw ArgumentError('漫画阅读设置无效');
    }
  }

  int displayIndex(int ordinal, int count) =>
      reverse ? count - 1 - ordinal : ordinal;
  int sourceIndex(int display, int count) =>
      reverse ? count - 1 - display : display;
}

class ComicPosition {
  const ComicPosition(this.page, {this.fraction = 0});
  final int page;
  final double fraction;
  Map<String, Object> toJson() => {'page': page, 'fraction': fraction};
  factory ComicPosition.fromJson(Map<dynamic, dynamic> value) => ComicPosition(
    value['page'] as int? ?? 0,
    fraction: (value['fraction'] as num?)?.toDouble() ?? 0,
  );
  bool validFor(int count) =>
      page >= 0 &&
      page < count &&
      fraction.isFinite &&
      fraction >= 0 &&
      fraction <= 1;
}
