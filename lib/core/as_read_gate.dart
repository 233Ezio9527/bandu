import 'dart:async';

/// Admission timing only; the caller must separately check current read scope,
/// unchanged inputs, a complete chapter / 3000-unit candidate and API quotas.
/// A two-second read mark cannot itself grant permission or reset the idle
/// deadline. The controller keeps run permission separate from persisted jobs.
class AsReadGate {
  AsReadGate(this.onReady, {this.delay = const Duration(seconds: 10)});
  final void Function() onReady;
  final Duration delay;
  Timer? _timer;
  bool _active = false, _idle = false, _candidate = false;
  bool _ready = false, _delivered = false, _disposed = false;

  void update({
    required bool active,
    required bool idle,
    required bool candidate,
  }) {
    if (_disposed) return;
    final wasWaiting = _active && _idle;
    _active = active;
    _idle = idle;
    _candidate = candidate;
    if (!active || !idle) {
      _timer?.cancel();
      _timer = null;
      _ready = false;
      _delivered = false;
      return;
    }
    if (!candidate) _delivered = false;
    if (!wasWaiting) {
      _timer = Timer(delay, () {
        _timer = null;
        _ready = true;
        _emit();
      });
    }
    _emit();
  }

  void _emit() {
    if (!_disposed && _active && _idle && _ready && _candidate && !_delivered) {
      _delivered = true;
      onReady();
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}
