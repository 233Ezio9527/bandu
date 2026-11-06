import 'package:characters/characters.dart';

/// List previews need a few visible lines, not an entire 8,000-unit paragraph.
/// Preserve grapheme boundaries; original notes remain untouched in storage.
String ideaPreview(String text, {int maxUnits = 480}) {
  if (maxUnits < 1) throw ArgumentError.value(maxUnits, 'maxUnits');
  if (text.length <= maxUnits) return text;
  final preview = StringBuffer();
  var units = 0;
  for (final grapheme in text.characters) {
    if (units + grapheme.length > maxUnits) break;
    preview.write(grapheme);
    units += grapheme.length;
  }
  return '$preview…';
}
