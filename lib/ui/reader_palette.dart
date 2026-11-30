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
        original.colorScheme.surfaceContainerLow,
        original.scaffoldBackgroundColor,
        original.colorScheme.surface,
        original.dividerColor,
        (original.brightness == Brightness.dark
                ? SystemUiOverlayStyle.light
                : SystemUiOverlayStyle.dark)
            .copyWith(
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
          onSurfaceVariant: Color.lerp(foreground, background, .16),
          surfaceContainerLowest: background,
          surfaceContainerLow: Color.lerp(background, foreground, .035),
          surfaceContainer: Color.lerp(background, foreground, .055),
          surfaceContainerHigh: Color.lerp(background, foreground, .08),
          surfaceContainerHighest: Color.lerp(background, foreground, .11),
          outline: Color.lerp(background, foreground, .46),
          outlineVariant: Color.lerp(background, foreground, .22),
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
    ShapeBorder? ruled(ShapeBorder? shape) => shape is OutlinedBorder
        ? shape.copyWith(side: BorderSide(color: scheme.outlineVariant))
        : shape;
    final theme = original.copyWith(
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: background,
      canvasColor: background,
      primaryTextTheme: original.primaryTextTheme.apply(
        bodyColor: foreground,
        displayColor: foreground,
      ),
      textTheme: original.textTheme.apply(
        bodyColor: foreground,
        displayColor: foreground,
      ),
      iconTheme: original.iconTheme.copyWith(color: foreground),
      dividerColor: scheme.outlineVariant,
      dividerTheme: original.dividerTheme.copyWith(
        color: scheme.outlineVariant,
      ),
      cardTheme: original.cardTheme.copyWith(
        color: scheme.surfaceContainerLow,
        shape: ruled(original.cardTheme.shape),
      ),
      dialogTheme: original.dialogTheme.copyWith(
        backgroundColor: scheme.surface,
      ),
      popupMenuTheme: original.popupMenuTheme.copyWith(
        color: scheme.surface,
        shape: ruled(original.popupMenuTheme.shape),
      ),
      appBarTheme: original.appBarTheme.copyWith(
        backgroundColor: background,
        foregroundColor: foreground,
        shape: Border(bottom: BorderSide(color: scheme.outlineVariant)),
        titleTextStyle: original.appBarTheme.titleTextStyle?.copyWith(
          color: foreground,
        ),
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
