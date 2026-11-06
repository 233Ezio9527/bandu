import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/reading_options.dart';
import 'window_appearance.dart';

/// A text-book override links the surrounding controls to its reading canvas.
/// With publication colors selected, the application's original theme remains.
class ReaderPalette {
  ReaderPalette(
    this.theme,
    this.panel,
    this.chrome,
    this.toolbar,
    this.divider,
    this.systemStyle,
  );
  final ThemeData theme;
  final Color panel, chrome, toolbar, divider;
  final SystemUiOverlayStyle systemStyle;

  /// Resolve publication colours first, then apply the device appearance once.
  /// Callers must pass an unmodified theme to [resolve].
  ReaderPalette transform(WindowAppearance appearance) => ReaderPalette(
    appearance.theme(theme),
    appearance.background(panel),
    appearance.background(chrome),
    appearance.background(toolbar),
    appearance.background(divider),
    systemStyle,
  );

  factory ReaderPalette.resolve(ReadingOptions options, ThemeData original) {
    if (options.background == null || options.foreground == null) {
      return ReaderPalette(
        original,
        const Color(0xffeaeee8),
        const Color(0xfff4f3ed),
        const Color(0xfff3f6f1),
        const Color(0xffd4ddd5),
        SystemUiOverlayStyle.dark.copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: original.scaffoldBackgroundColor,
        ),
      );
    }
    final background = Color(options.background!),
        foreground = Color(options.foreground!);
    final brightness = ThemeData.estimateBrightnessForColor(background);
    final primary = Color.lerp(foreground, original.colorScheme.primary, .15)!;
    final scheme =
        ColorScheme.fromSeed(
          seedColor: original.colorScheme.primary,
          brightness: brightness,
        ).copyWith(
          surface: background,
          onSurface: foreground,
          primary: primary,
          onPrimary: background,
          secondary: primary,
          onSecondary: background,
          surfaceTint: Colors.transparent,
        );
    final system =
        (brightness == Brightness.dark
                ? SystemUiOverlayStyle.light
                : SystemUiOverlayStyle.dark)
            .copyWith(
              statusBarColor: Colors.transparent,
              systemNavigationBarColor: background,
              systemNavigationBarIconBrightness: brightness == Brightness.dark
                  ? Brightness.light
                  : Brightness.dark,
            );
    final theme = original.copyWith(
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: background,
      textTheme: original.textTheme.apply(
        bodyColor: foreground,
        displayColor: foreground,
      ),
      iconTheme: original.iconTheme.copyWith(color: foreground),
      dividerColor: Color.lerp(background, foreground, .22),
      appBarTheme: original.appBarTheme.copyWith(
        backgroundColor: background,
        foregroundColor: foreground,
        systemOverlayStyle: system,
      ),
    );
    return ReaderPalette(
      theme,
      Color.lerp(background, foreground, .05)!,
      background,
      Color.lerp(background, foreground, .08)!,
      Color.lerp(background, foreground, .2)!,
      system,
    );
  }
}
