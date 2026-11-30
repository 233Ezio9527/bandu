import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/window_appearance_preferences.dart';

class WindowAppearanceController extends ChangeNotifier {
  WindowAppearanceController(this.preferences);
  final WindowAppearancePreferences preferences;
  static const _channel = MethodChannel('dev.bandu/window-appearance');
  static WindowAppearanceController? _nativeOwner;
  WindowAppearanceSettings settings = const WindowAppearanceSettings();
  bool ready = false;
  bool supported = false;
  bool customFrameEnabled = false;
  bool maximized = false;
  bool _closed = false;
  String? error;
  int recoveryRevision = 0;
  Future<void>? _initializing;

  Future<void> initialize() => _initializing ??= _load();

  Future<void> _load() async {
    final saved = await preferences.load();
    if (_closed) return;
    try {
      if (Platform.isWindows) {
        _nativeOwner = this;
        _channel.setMethodCallHandler((call) async {
          if (call.method == 'windowStateChanged' && !_closed) {
            _updateWindowState(call.arguments);
          }
        });
        supported =
            await _channel.invokeMethod<bool>('setTransparencyEnabled', true) ??
            false;
        if (supported && !_closed) {
          try {
            customFrameEnabled =
                await _channel.invokeMethod<bool>(
                  'setCustomFrameEnabled',
                  true,
                ) ??
                false;
            _updateWindowState(
              await _channel.invokeMethod<Object?>('getWindowState'),
            );
          } catch (_) {
            error = customFrameEnabled
                ? '窗口状态暂未同步，仍可使用窗口按钮。'
                : '边框透明未能启用，已保留系统标题栏。';
          }
        }
      }
      if (!supported) error = '当前窗口无法启用桌面透明效果。';
    } catch (_) {
      error = '桌面透明效果启用失败，请重启后重试。';
    }
    if (_closed) return;
    if (supported) settings = saved;
    ready = true;
    notifyListeners();
  }

  void _updateWindowState(Object? state) {
    if (_closed || state is! Map) return;
    if (state['customFrame'] is bool) {
      customFrameEnabled = state['customFrame'] as bool;
    }
    if (state['maximized'] is bool) maximized = state['maximized'] as bool;
    notifyListeners();
  }

  Future<void> windowAction(String action) async {
    if (_closed || !customFrameEnabled) return;
    try {
      await _channel.invokeMethod<void>(action);
    } catch (_) {
      if (_closed) return;
      error = '窗口操作未能完成，请重试；可使用 Alt + F4 关闭窗口。';
      notifyListeners();
    }
  }

  void preview(WindowAppearanceSettings value) {
    value.validate();
    if (!ready || !supported || _closed) return;
    settings = value;
    notifyListeners();
  }

  Future<void> restoreDefaults() async {
    await initialize();
    if (_closed) return;
    recoveryRevision++;
    settings = const WindowAppearanceSettings();
    error = null;
    notifyListeners();
    try {
      await preferences.save(settings);
    } catch (_) {
      if (_closed) return;
      error = '已恢复本次显示，但默认值保存失败，请在窗口透明度设置中重试。';
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _closed = true;
    if (identical(_nativeOwner, this)) {
      _nativeOwner = null;
      _channel.setMethodCallHandler(null);
    }
    super.dispose();
  }
}

class WindowAppearanceHost extends StatefulWidget {
  const WindowAppearanceHost({
    super.key,
    required this.root,
    required this.child,
  });
  final Directory root;
  final Widget child;
  @override
  State<WindowAppearanceHost> createState() => _WindowAppearanceHostState();
}

class _WindowAppearanceHostState extends State<WindowAppearanceHost> {
  late final controller = WindowAppearanceController(
    WindowAppearancePreferences(widget.root),
  );
  @override
  void initState() {
    super.initState();
    controller.initialize();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (_, _) => WindowAppearance(
      settings: controller.settings,
      controller: controller,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(
            LogicalKeyboardKey.digit0,
            control: true,
            alt: true,
          ): () =>
              unawaited(controller.restoreDefaults()),
          const SingleActivator(
            LogicalKeyboardKey.numpad0,
            control: true,
            alt: true,
          ): () =>
              unawaited(controller.restoreDefaults()),
        },
        child: widget.child,
      ),
    ),
  );
}

class WindowAppearance extends InheritedWidget {
  const WindowAppearance({
    super.key,
    this.settings = const WindowAppearanceSettings(),
    this.controller,
    required super.child,
  });
  final WindowAppearanceSettings settings;
  final WindowAppearanceController? controller;
  static const _opaque = WindowAppearance(child: SizedBox.shrink());
  static WindowAppearance of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WindowAppearance>() ?? _opaque;

  Color background(Color color) =>
      color.withValues(alpha: color.a * settings.backgroundOpacity);
  Color foreground(Color color) =>
      color.withValues(alpha: color.a * settings.fontOpacity);
  static ThemeData rawTheme(ThemeData theme) =>
      theme.extension<_OriginalAppearanceTheme>()?.original ?? theme;

  ThemeData theme(ThemeData original) {
    original = rawTheme(original);
    if (settings.backgroundOpacity == 1 && settings.fontOpacity == 1) {
      return original;
    }
    final colors = original.colorScheme;
    final scheme = colors.copyWith(
      surface: background(colors.surface),
      surfaceDim: background(colors.surfaceDim),
      surfaceBright: background(colors.surfaceBright),
      surfaceContainerLowest: background(colors.surfaceContainerLowest),
      surfaceContainerLow: background(colors.surfaceContainerLow),
      surfaceContainer: background(colors.surfaceContainer),
      surfaceContainerHigh: background(colors.surfaceContainerHigh),
      surfaceContainerHighest: background(colors.surfaceContainerHighest),
      onSurface: foreground(colors.onSurface),
      onSurfaceVariant: foreground(colors.onSurfaceVariant),
      primary: foreground(colors.primary),
      onPrimary: foreground(colors.onPrimary),
      primaryContainer: background(colors.primaryContainer),
      onPrimaryContainer: foreground(colors.onPrimaryContainer),
      secondary: foreground(colors.secondary),
      onSecondary: foreground(colors.onSecondary),
      secondaryContainer: background(colors.secondaryContainer),
      onSecondaryContainer: foreground(colors.onSecondaryContainer),
      tertiary: foreground(colors.tertiary),
      onTertiary: foreground(colors.onTertiary),
      tertiaryContainer: background(colors.tertiaryContainer),
      onTertiaryContainer: foreground(colors.onTertiaryContainer),
      error: foreground(colors.error),
      onError: foreground(colors.onError),
      errorContainer: background(colors.errorContainer),
      onErrorContainer: foreground(colors.onErrorContainer),
      outline: background(colors.outline),
      outlineVariant: background(colors.outlineVariant),
      inverseSurface: background(colors.inverseSurface),
      onInverseSurface: foreground(colors.onInverseSurface),
      inversePrimary: foreground(colors.inversePrimary),
      surfaceTint: Colors.transparent,
      shadow: background(colors.shadow),
      scrim: background(colors.scrim),
    );
    TextStyle? textStyle(TextStyle? style) => style?.copyWith(
      color: style.foreground == null
          ? foreground(style.color ?? colors.onSurface)
          : null,
    );
    TextTheme text(TextTheme base) => base.copyWith(
      displayLarge: textStyle(base.displayLarge),
      displayMedium: textStyle(base.displayMedium),
      displaySmall: textStyle(base.displaySmall),
      headlineLarge: textStyle(base.headlineLarge),
      headlineMedium: textStyle(base.headlineMedium),
      headlineSmall: textStyle(base.headlineSmall),
      titleLarge: textStyle(base.titleLarge),
      titleMedium: textStyle(base.titleMedium),
      titleSmall: textStyle(base.titleSmall),
      bodyLarge: textStyle(base.bodyLarge),
      bodyMedium: textStyle(base.bodyMedium),
      bodySmall: textStyle(base.bodySmall),
      labelLarge: textStyle(base.labelLarge),
      labelMedium: textStyle(base.labelMedium),
      labelSmall: textStyle(base.labelSmall),
    );
    BorderSide fadeSide(BorderSide side) =>
        side.copyWith(color: background(side.color));
    ShapeBorder? fadeOutline(ShapeBorder? shape) {
      if (shape is OutlinedBorder) {
        return shape.copyWith(side: fadeSide(shape.side));
      }
      if (shape is Border) {
        return Border(
          top: fadeSide(shape.top),
          bottom: fadeSide(shape.bottom),
          left: fadeSide(shape.left),
          right: fadeSide(shape.right),
        );
      }
      return shape;
    }

    return original.copyWith(
      colorScheme: scheme,
      scaffoldBackgroundColor: background(original.scaffoldBackgroundColor),
      canvasColor: background(original.canvasColor),
      cardColor: background(original.cardColor),
      dividerColor: background(original.dividerColor),
      dividerTheme: original.dividerTheme.copyWith(
        color: original.dividerTheme.color == null
            ? null
            : background(original.dividerTheme.color!),
      ),
      shadowColor: background(original.shadowColor),
      disabledColor: foreground(original.disabledColor),
      textTheme: text(original.textTheme),
      primaryTextTheme: text(original.primaryTextTheme),
      iconTheme: original.iconTheme.copyWith(
        color: foreground(original.iconTheme.color ?? colors.onSurface),
      ),
      appBarTheme: original.appBarTheme.copyWith(
        titleTextStyle: textStyle(original.appBarTheme.titleTextStyle),
        shape: fadeOutline(original.appBarTheme.shape),
        backgroundColor: background(
          original.appBarTheme.backgroundColor ?? colors.surface,
        ),
        foregroundColor: foreground(
          original.appBarTheme.foregroundColor ?? colors.onSurface,
        ),
        surfaceTintColor: Colors.transparent,
      ),
      cardTheme: original.cardTheme.copyWith(
        shape: fadeOutline(original.cardTheme.shape),
        color: background(
          original.cardTheme.color ?? colors.surfaceContainerLow,
        ),
        surfaceTintColor: Colors.transparent,
      ),
      dialogTheme: original.dialogTheme.copyWith(
        shape: fadeOutline(original.dialogTheme.shape),
        backgroundColor: background(
          original.dialogTheme.backgroundColor ?? colors.surfaceContainerHigh,
        ),
        surfaceTintColor: Colors.transparent,
      ),
      popupMenuTheme: original.popupMenuTheme.copyWith(
        shape: fadeOutline(original.popupMenuTheme.shape),
        color: background(
          original.popupMenuTheme.color ?? colors.surfaceContainer,
        ),
        surfaceTintColor: Colors.transparent,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: (original.filledButtonTheme.style ?? const ButtonStyle()).merge(
          FilledButton.styleFrom(
            backgroundColor: background(colors.primary),
            foregroundColor: foreground(colors.onPrimary),
            disabledForegroundColor: foreground(
              colors.onSurface.withValues(alpha: .38),
            ),
            disabledBackgroundColor: background(
              colors.onSurface.withValues(alpha: .12),
            ),
          ),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: (original.elevatedButtonTheme.style ?? const ButtonStyle())
            .merge(
              ElevatedButton.styleFrom(
                backgroundColor: background(colors.surfaceContainerLow),
                foregroundColor: foreground(colors.primary),
                surfaceTintColor: Colors.transparent,
                disabledForegroundColor: foreground(
                  colors.onSurface.withValues(alpha: .38),
                ),
                disabledBackgroundColor: background(
                  colors.onSurface.withValues(alpha: .12),
                ),
              ),
            ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: (original.textButtonTheme.style ?? const ButtonStyle()).merge(
          TextButton.styleFrom(
            foregroundColor: foreground(colors.primary),
            disabledForegroundColor: foreground(
              colors.onSurface.withValues(alpha: .38),
            ),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: (original.outlinedButtonTheme.style ?? const ButtonStyle())
            .merge(
              OutlinedButton.styleFrom(
                foregroundColor: foreground(colors.primary),
                disabledForegroundColor: foreground(
                  colors.onSurface.withValues(alpha: .38),
                ),
              ),
            ),
      ),
      inputDecorationTheme: original.inputDecorationTheme.copyWith(
        labelStyle: TextStyle(color: foreground(colors.onSurfaceVariant)),
        floatingLabelStyle: TextStyle(color: foreground(colors.primary)),
        hintStyle: TextStyle(color: foreground(colors.onSurfaceVariant)),
        helperStyle: TextStyle(color: foreground(colors.onSurfaceVariant)),
        counterStyle: TextStyle(color: foreground(colors.onSurfaceVariant)),
        errorStyle: TextStyle(color: foreground(colors.error)),
      ),
      extensions: [
        ...original.extensions.values.where(
          (value) => value is! _OriginalAppearanceTheme,
        ),
        _OriginalAppearanceTheme(original),
      ],
    );
  }

  @override
  bool updateShouldNotify(WindowAppearance oldWidget) =>
      settings != oldWidget.settings ||
      controller != oldWidget.controller ||
      controller != null;
}

class _OriginalAppearanceTheme
    extends ThemeExtension<_OriginalAppearanceTheme> {
  const _OriginalAppearanceTheme(this.original);
  final ThemeData original;
  @override
  _OriginalAppearanceTheme copyWith({ThemeData? original}) =>
      _OriginalAppearanceTheme(original ?? this.original);
  @override
  _OriginalAppearanceTheme lerp(
    covariant _OriginalAppearanceTheme? other,
    double t,
  ) => t < .5 ? this : other ?? this;
}
