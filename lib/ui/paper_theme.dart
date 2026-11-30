import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

/// Paper, binding cloth and ink from the original 纸间 design.
ThemeData paperTheme({TargetPlatform? platform}) {
  const ink = Color(0xff243c31);
  const accent = Color(0xff315843);
  const paper = Color(0xfffffefa);
  const ground = Color(0xfff7f6f2);
  const rule = Color(0xffdedfd5);
  final scheme = ColorScheme.fromSeed(seedColor: accent).copyWith(
    primary: accent,
    onPrimary: paper,
    primaryContainer: const Color(0xffe4eadf),
    onPrimaryContainer: ink,
    secondary: const Color(0xff526854),
    onSecondary: paper,
    secondaryContainer: const Color(0xffe4eadf),
    onSecondaryContainer: ink,
    tertiary: const Color(0xff816537),
    tertiaryContainer: const Color(0xfff3e9d5),
    onTertiaryContainer: const Color(0xff49381c),
    surface: paper,
    onSurface: ink,
    onSurfaceVariant: const Color(0xff59655b),
    surfaceBright: paper,
    surfaceDim: const Color(0xffdfdfd5),
    surfaceContainerLowest: paper,
    surfaceContainerLow: ground,
    surfaceContainer: const Color(0xffeeeee7),
    surfaceContainerHigh: const Color(0xffe9e9e1),
    surfaceContainerHighest: const Color(0xffe3e5dc),
    outline: const Color(0xff80897d),
    outlineVariant: rule,
    surfaceTint: Colors.transparent,
  );
  final base = ThemeData(
    useMaterial3: true,
    platform: platform,
    colorScheme: scheme,
    fontFamily: (platform ?? defaultTargetPlatform) == TargetPlatform.windows
        ? 'Microsoft YaHei'
        : null,
    scaffoldBackgroundColor: ground,
  );
  final type = base.textTheme;
  TextStyle heading(TextStyle style) => style.copyWith(
    fontFamily: 'SimSun',
    fontFamilyFallback: const ['Songti SC', 'serif'],
    fontWeight: FontWeight.w600,
    letterSpacing: .5,
  );
  const control = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(7)),
  );
  final button = ButtonStyle(shape: WidgetStatePropertyAll(control));
  return base.copyWith(
    textTheme: type.copyWith(
      headlineLarge: heading(type.headlineLarge!),
      headlineMedium: heading(type.headlineMedium!),
      headlineSmall: heading(type.headlineSmall!),
      titleLarge: heading(type.titleLarge!),
      titleMedium: type.titleMedium!.copyWith(fontWeight: FontWeight.w600),
      bodyMedium: type.bodyMedium!.copyWith(height: 1.55, letterSpacing: .1),
    ),
    appBarTheme: AppBarThemeData(
      centerTitle: false,
      elevation: 0,
      scrolledUnderElevation: 0,
      backgroundColor: paper,
      foregroundColor: ink,
      shape: const Border(bottom: BorderSide(color: rule)),
      titleTextStyle: heading(type.titleLarge!).copyWith(fontSize: 23),
    ),
    cardTheme: const CardThemeData(
      elevation: 0,
      margin: EdgeInsets.symmetric(vertical: 5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(8)),
        side: BorderSide(color: rule),
      ),
    ),
    dialogTheme: const DialogThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
      elevation: 4,
      backgroundColor: paper,
    ),
    popupMenuTheme: const PopupMenuThemeData(
      elevation: 3,
      color: paper,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(8)),
        side: BorderSide(color: rule),
      ),
    ),
    inputDecorationTheme: const InputDecorationThemeData(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(6)),
      ),
      contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      helperMaxLines: 4,
      errorMaxLines: 4,
    ),
    chipTheme: base.chipTheme.copyWith(shape: control),
    filledButtonTheme: FilledButtonThemeData(style: button),
    outlinedButtonTheme: OutlinedButtonThemeData(style: button),
    elevatedButtonTheme: ElevatedButtonThemeData(style: button),
    textButtonTheme: TextButtonThemeData(style: button),
    floatingActionButtonTheme: const FloatingActionButtonThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(9)),
      ),
      elevation: 1,
    ),
    dividerTheme: const DividerThemeData(thickness: 1, space: 1),
    tabBarTheme: TabBarThemeData(labelStyle: type.titleSmall, dividerHeight: 1),
    listTileTheme: const ListTileThemeData(horizontalTitleGap: 14),
  );
}
