import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

NativeWarmUpTestBinding? _installedBinding;

/// Reuse the binding installed by the SDK testExecutable hook. The raw legacy
/// entry may install it on first use too; an existing SDK base binding is never
/// replaced with another binding. A missing hook is a configuration error.
NativeWarmUpTestBinding ensureNativeWarmUpBinding() {
  final installed = _installedBinding;
  if (installed != null) return installed;
  if (BindingBase.debugBindingType() != null) {
    final existing = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
    if (existing is NativeWarmUpTestBinding) {
      return _installedBinding = existing;
    }
    throw StateError(
      'Native warm-up binding must be initialized by flutter_test_config.dart '
      'before the SDK test main; use BANDU_NATIVE_WARM_UP_BINDING=true',
    );
  }
  return _installedBinding = NativeWarmUpTestBinding();
}

/// Native UI regression only. Identical timestamp/resetEpoch/pump behavior to
/// the original completion/restore bindings. These warm-up frames never prove
/// ordinary-binary OS input, display frame rate, memory, or photon latency.
class NativeWarmUpTestBinding extends IntegrationTestWidgetsFlutterBinding {
  final _wall = Stopwatch()..start();
  Duration _lastRaw = Duration.zero, _lastWall = Duration.zero;
  var _warmUpEpochPending = false;
  @override
  void handleBeginFrame(Duration? rawTimeStamp) {
    _warmUpEpochPending = rawTimeStamp == null;
    final now = _wall.elapsed;
    var raw = rawTimeStamp ?? _lastRaw + (now - _lastWall);
    if (raw < _lastRaw) raw = _lastRaw;
    _lastRaw = raw;
    _lastWall = now;
    super.handleBeginFrame(raw);
  }

  @override
  void resetEpoch() {
    if (_warmUpEpochPending) {
      _warmUpEpochPending = false;
      return;
    }
    super.resetEpoch();
  }

  @override
  Future<void> pump([
    Duration? duration,
    EnginePhase newPhase = EnginePhase.sendSemanticsUpdate,
  ]) {
    final pending = super.pump(duration, newPhase);
    final heartbeat = Timer.periodic(
      const Duration(milliseconds: 30),
      (_) => scheduleWarmUpFrame(),
    );
    return pending
        .timeout(const Duration(seconds: 15))
        .whenComplete(heartbeat.cancel);
  }
}
