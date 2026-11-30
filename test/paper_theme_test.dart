import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/window_appearance_preferences.dart';
import 'package:bandu_reader/ui/paper_theme.dart';
import 'package:bandu_reader/ui/reader_palette.dart';
import 'package:bandu_reader/ui/window_appearance.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('paper navigation and secondary text remain legible on every sheet', () {
    final colors = paperTheme(platform: TargetPlatform.windows).colorScheme;
    double contrast(Color light, Color dark) =>
        (light.computeLuminance() + .05) / (dark.computeLuminance() + .05);
    for (final background in [
      colors.surface,
      colors.surfaceContainer,
      colors.secondaryContainer,
    ]) {
      expect(contrast(background, colors.onSurfaceVariant), greaterThan(4.5));
      expect(contrast(background, colors.onSurface), greaterThan(4.5));
    }
    expect(contrast(colors.onPrimary, colors.primary), greaterThan(4.5));
  });

  test('paper controls follow the book and independent window alpha', () {
    final original = paperTheme(platform: TargetPlatform.windows);
    const book = ReadingOptions(background: 0xff161b18, foreground: 0xffe4e9df);
    final palette = ReaderPalette.resolve(book, original);
    const appearance = WindowAppearance(
      settings: WindowAppearanceSettings(
        backgroundOpacity: .4,
        fontOpacity: .8,
      ),
      child: SizedBox.shrink(),
    );
    final faded = palette.transform(appearance).theme;
    expect(
      faded.dialogTheme.backgroundColor,
      appearance.background(const Color(0xff161b18)),
    );
    expect(
      faded.appBarTheme.titleTextStyle!.color,
      appearance.foreground(const Color(0xffe4e9df)),
    );
    final line = (faded.appBarTheme.shape as Border).bottom;
    expect(line.color.a, closeTo(.4, .001));
    expect(
      faded.filledButtonTheme.style!.shape!.resolve({}),
      original.filledButtonTheme.style!.shape!.resolve({}),
    );
    expect(WindowAppearance.rawTheme(faded), same(palette.theme));
  });
}
