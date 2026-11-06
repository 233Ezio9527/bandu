import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A single reader owns the channel. Old reader disposal cannot disable its
/// replacement, and queued transitions cannot resurrect background interception.
class VolumePageKeys with WidgetsBindingObserver {
  VolumePageKeys({
    required this.available,
    required this.onTurn,
    this.onError,
    bool? android,
  }) : supported = android ?? Platform.isAndroid {
    if (!supported) {
      return;
    }
    _owner = this;
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(update);
    _channel.setMethodCallHandler(_handle);
    update();
  }
  static const _channel = MethodChannel('dev.bandu/volume_pages');
  static VolumePageKeys? _owner;
  static Future<void>? _queue;
  static void _enqueue(Future<void> Function() action) {
    final previous = _queue ?? Future<void>.value();
    late final Future<void> current;
    void release() {
      if (identical(_queue, current)) {
        _queue = null;
      }
    }

    current = previous.catchError((Object _) {}).then((_) => action());
    _queue = current;
    current.then<void>(
      (_) => release(),
      onError: (Object error, StackTrace stack) {
        release();
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'reader volume page controls',
          ),
        );
      },
    );
  }

  final bool supported;
  final bool Function() available;
  final Future<void> Function(int) onTurn;
  final ValueChanged<String>? onError;
  bool _disposed = false;
  int _epoch = 0;
  bool? _sent;
  bool get _foreground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  bool get _editing {
    final context = FocusManager.instance.primaryFocus?.context;
    return context?.widget is EditableText ||
        context?.widget is TextField ||
        context?.findAncestorWidgetOfExactType<TextField>() != null ||
        context?.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool get _allowed =>
      !_disposed &&
      identical(_owner, this) &&
      _foreground &&
      !_editing &&
      available();
  Future<void> _handle(MethodCall call) async {
    final direction = call.arguments;
    if (call.method != 'turn' ||
        direction is! int ||
        (direction != -1 && direction != 1) ||
        !_allowed) {
      return;
    }
    try {
      await onTurn(direction);
    } catch (_) {
      if (!_disposed && identical(_owner, this)) {
        onError?.call('音量键翻页未完成，请用屏幕控件重试。');
      }
    }
  }

  void update() {
    if (!supported || _disposed || !identical(_owner, this)) {
      return;
    }
    final epoch = ++_epoch;
    _enqueue(() async {
      if (_disposed || !identical(_owner, this) || epoch != _epoch) {
        return;
      }
      final enabled = _allowed;
      if (_sent == enabled) {
        return;
      }
      try {
        await _channel
            .invokeMethod<void>('setEnabled', {'enabled': enabled})
            .timeout(const Duration(seconds: 3));
        if (!_disposed && identical(_owner, this) && epoch == _epoch) {
          _sent = enabled;
        }
      } catch (_) {
        _sent = null;
        if (enabled &&
            !_disposed &&
            identical(_owner, this) &&
            epoch == _epoch) {
          onError?.call('音量键翻页暂不可用，仍可使用屏幕控件。');
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Android's native onPause also disables synchronously; this clears the
    // Dart transition and enables again only after the reader is foreground.
    _sent = null;
    update();
  }

  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _epoch++;
    if (!supported) {
      return;
    }
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeListener(update);
    if (!identical(_owner, this)) {
      return;
    }
    _owner = null;
    _channel.setMethodCallHandler(null);
    _enqueue(() async {
      if (_owner != null) {
        return;
      }
      try {
        await _channel
            .invokeMethod<void>('setEnabled', {'enabled': false})
            .timeout(const Duration(seconds: 3));
      } catch (_) {
        /* Native onPause/disposal remains disabled. */
      }
    });
  }
}
