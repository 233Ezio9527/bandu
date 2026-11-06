import 'dart:async';

import 'package:flutter/services.dart';

/// Serializes system-bar requests so a delayed immersive request cannot win
/// after returning to the shelf or backgrounding the application.
class ReaderSystemUi {
  static const _channel = MethodChannel('dev.bandu/reader-system-ui');
  Future<void> _pending = Future.value();
  Object? _wanted;
  bool _android = false;

  void update({
    required bool android,
    required bool immersive,
    required SystemUiOverlayStyle style,
  }) {
    _android = android;
    final request = (android, immersive, style);
    if (_wanted == request) return;
    _wanted = request;
    _pending = _pending
        .then((_) async {
          if (_wanted != request || !android) return;
          // Flutter's immersive modes are ignored when targeting API 36. Use
          // the native insets controller while retaining edge-to-edge layout.
          await _channel.invokeMethod<void>('setImmersive', immersive);
          if (_wanted == request) SystemChrome.setSystemUIOverlayStyle(style);
        })
        .catchError((Object _) {});
  }

  Future<void> restore() {
    update(
      android: _android,
      immersive: false,
      style: SystemUiOverlayStyle.dark,
    );
    return _pending;
  }
}
