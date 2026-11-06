class PdfReadingOptions {
  const PdfReadingOptions({this.mode = 'scroll', this.fit = 'width'});
  final String mode, fit;
  PdfReadingOptions copyWith({String? mode, String? fit}) =>
      PdfReadingOptions(mode: mode ?? this.mode, fit: fit ?? this.fit);
  Map<String, Object> toJson() => {'mode': mode, 'fit': fit};
  factory PdfReadingOptions.fromJson(Map<dynamic, dynamic> value) {
    final result = PdfReadingOptions(
      mode: value['mode'] as String? ?? 'scroll',
      fit: value['fit'] as String? ?? 'width',
    );
    result.validate();
    return result;
  }
  void validate() {
    if (!['scroll', 'paged'].contains(mode) ||
        !['width', 'page'].contains(fit)) {
      throw ArgumentError('PDF 阅读设置无效');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PdfReadingOptions && other.mode == mode && other.fit == fit;
  @override
  int get hashCode => Object.hash(mode, fit);
}

/// Coordinates belong to the viewer's current source page. A preceding page's
/// tiny visible tail must not change the displayed/bookmarked page identity.
/// Negative fractions retain surrounding whitespace for fitted short pages.
/// A null zoom follows the chosen fit mode; custom zoom is relative to width.
class PdfPosition {
  const PdfPosition(
    this.page, {
    this.fraction = 0,
    this.xFraction = 0,
    this.zoomRatio,
  });
  final int page;
  final double fraction, xFraction;
  final double? zoomRatio;
  Map<String, Object?> toJson() => {
    'page': page,
    'fraction': fraction,
    'xFraction': xFraction,
    'zoomRatio': zoomRatio,
  };
  factory PdfPosition.fromJson(Map<dynamic, dynamic> value) => PdfPosition(
    value['page'] as int? ?? 0,
    fraction: (value['fraction'] as num?)?.toDouble() ?? 0,
    xFraction: (value['xFraction'] as num?)?.toDouble() ?? 0,
    zoomRatio: (value['zoomRatio'] as num?)?.toDouble(),
  );
  bool validFor(int count) =>
      page >= 0 &&
      page < count &&
      fraction.isFinite &&
      fraction >= -10000 &&
      fraction <= 1 &&
      xFraction.isFinite &&
      xFraction.abs() <= 10000 &&
      (zoomRatio == null ||
          zoomRatio!.isFinite && zoomRatio! > 0 && zoomRatio! <= 64);
}
