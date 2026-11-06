import 'dart:async';
import 'dart:collection';

class AiWorkCancelled implements Exception {
  const AiWorkCancelled();
  @override
  String toString() => '等待中的 AI 任务已取消';
}

class AiWorkLease {
  AiWorkLease._(this._release);
  void Function()? _release;
  void release() {
    final release = _release;
    _release = null;
    release?.call();
  }
}

class _WaitingWork {
  _WaitingWork(this.background);
  final bool background;
  final ready = Completer<AiWorkLease>();
  bool granted = false, settled = false, eligible = false;
}

/// One transport at a time. An active request finishes normally; queued reader
/// questions take priority over the next background parsing packet.
class AiWorkCoordinator {
  AiWorkCoordinator({this.onChanged});
  final void Function()? onChanged;
  final _interactive = Queue<_WaitingWork>(),
      _background = Queue<_WaitingWork>();
  bool _active = false, _activeBackground = false, _scheduled = false;
  bool get backgroundActive => _active && _activeBackground;
  int get waitingInteractive => _interactive.length;
  int get waitingBackground => _background.length;

  Future<AiWorkLease> acquire({
    bool background = false,
    Future<void>? cancelled,
  }) {
    final work = _WaitingWork(background),
        queue = background ? _background : _interactive;
    queue.add(work);
    cancelled?.then((_) {
      if (work.granted || work.settled) return;
      work.settled = true;
      queue.remove(work);
      work.ready.completeError(const AiWorkCancelled());
      onChanged?.call();
      _schedule();
    });
    if (cancelled == null) {
      work.eligible = true;
    } else {
      // A pump queued by the previous lease must not beat an already-resolved
      // cancellation. Keep its queue position while allowing that notification
      // one microtask to settle; do not let lower-priority work pass it.
      scheduleMicrotask(() {
        if (work.settled) return;
        work.eligible = true;
        _schedule();
      });
    }
    onChanged?.call();
    _schedule();
    return work.ready.future;
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      if (_active) return;
      final queue = _interactive.isNotEmpty ? _interactive : _background;
      if (queue.isEmpty) return;
      if (!queue.first.eligible) return;
      final work = queue.removeFirst();
      work.granted = true;
      work.settled = true;
      _active = true;
      _activeBackground = work.background;
      work.ready.complete(
        AiWorkLease._(() {
          _active = false;
          _activeBackground = false;
          onChanged?.call();
          _schedule();
        }),
      );
      onChanged?.call();
    });
  }
}
