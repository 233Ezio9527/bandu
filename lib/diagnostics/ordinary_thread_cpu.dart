// Windows UI-thread counters. Constructed only by an explicitly owned fixture.
import 'dart:ffi';
import 'dart:io';

class OrdinaryThreadCpu {
  OrdinaryThreadCpu._(
    this._memory,
    this._threadId,
    this._cycles,
    this._times,
    this._release,
  );

  final Pointer<Uint8> _memory;
  final int Function() _threadId;
  final int Function(Pointer<Void>, Pointer<Uint64>) _cycles;
  final int Function(
    Pointer<Void>,
    Pointer<Uint64>,
    Pointer<Uint64>,
    Pointer<Uint64>,
    Pointer<Uint64>,
  )
  _times;
  final int Function(Pointer<Void>, int, int) _release;

  static OrdinaryThreadCpu? open() {
    if (!Platform.isWindows) return null;
    final kernel = DynamicLibrary.open('kernel32.dll');
    final allocate = kernel
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>, IntPtr, Uint32, Uint32),
          Pointer<Void> Function(Pointer<Void>, int, int, int)
        >('VirtualAlloc');
    final memory = allocate(nullptr, 4096, 0x3000, 0x04).cast<Uint8>();
    if (memory.address == 0) throw StateError('CPU observer allocation failed');
    return OrdinaryThreadCpu._(
      memory,
      kernel.lookupFunction<Uint32 Function(), int Function()>(
        'GetCurrentThreadId',
      ),
      kernel.lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint64>),
        int Function(Pointer<Void>, Pointer<Uint64>)
      >('QueryThreadCycleTime'),
      kernel.lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Void>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetThreadTimes'),
      kernel.lookupFunction<
        Int32 Function(Pointer<Void>, IntPtr, Uint32),
        int Function(Pointer<Void>, int, int)
      >('VirtualFree'),
    );
  }

  Map<String, Object> snapshot() {
    final buffer = _memory.cast<Uint64>();
    final thread = Pointer<Void>.fromAddress(
      -2,
    ); // GetCurrentThread pseudo handle.
    final threadId = _threadId();
    final cyclesKnown = _cycles(thread, buffer) != 0;
    final timesKnown =
        _times(thread, buffer + 1, buffer + 2, buffer + 3, buffer + 4) != 0;
    return {
      'threadId': threadId,
      'cyclesKnown': cyclesKnown,
      'threadTimesKnown': timesKnown,
      'cycles': cyclesKnown ? buffer[0] : 0,
      'kernel100ns': timesKnown ? buffer[3] : 0,
      'user100ns': timesKnown ? buffer[4] : 0,
    };
  }

  void close() => _release(_memory.cast<Void>(), 0, 0x8000);
}
