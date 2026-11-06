/// A display anchor augments canonical text coordinates; it grants no read or
/// AI scope. The source book remains immutable, so resource identities persist.
class EpubVisualPosition {
  const EpubVisualPosition({
    required this.offset,
    required this.document,
    required this.resource,
    this.occurrence = 0,
    this.fraction = 0,
  });
  final int offset, occurrence;
  final String document, resource;
  final double fraction;
  bool get valid =>
      offset >= 0 &&
      occurrence >= 0 &&
      occurrence < 100000 &&
      document.length <= 4096 &&
      resource.isNotEmpty &&
      resource.length <= 4096 &&
      !document.contains('\u0000') &&
      !resource.contains('\u0000') &&
      fraction.isFinite &&
      fraction >= 0 &&
      fraction <= 1;
  EpubVisualPosition at(double value) => EpubVisualPosition(
    offset: offset,
    document: document,
    resource: resource,
    occurrence: occurrence,
    fraction: value,
  );
  bool sameImage(EpubVisualPosition other) =>
      offset == other.offset &&
      document == other.document &&
      resource == other.resource &&
      occurrence == other.occurrence;
  Map<String, Object> toJson() {
    if (!valid) {
      throw ArgumentError('图片阅读位置无效');
    }
    return {
      'offset': offset,
      'document': document,
      'resource': resource,
      'occurrence': occurrence,
      'fraction': fraction,
    };
  }

  static EpubVisualPosition? decode(Object? value) {
    if (value is! Map ||
        value['offset'] is! int ||
        value['document'] is! String ||
        value['resource'] is! String ||
        value['occurrence'] is! int ||
        value['fraction'] is! num) {
      return null;
    }
    final result = EpubVisualPosition(
      offset: value['offset'] as int,
      document: value['document'] as String,
      resource: value['resource'] as String,
      occurrence: value['occurrence'] as int,
      fraction: (value['fraction'] as num).toDouble(),
    );
    return result.valid ? result : null;
  }
}
