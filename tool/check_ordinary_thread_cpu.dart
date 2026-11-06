// Checks the real Windows FFI ABI without Flutter input or synthetic CPU work.
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/diagnostics/ordinary_thread_cpu.dart';

void main() {
  final observer = OrdinaryThreadCpu.open();
  if (observer == null) throw StateError('Windows counters required');
  try {
    final before = observer.snapshot();
    final after = observer.snapshot();
    for (final value in [before, after]) {
      if (value['cyclesKnown'] != true ||
          value['threadTimesKnown'] != true ||
          value['threadId'] is! int) {
        throw StateError('Native counter call failed: $value');
      }
    }
    if (before['threadId'] != after['threadId'] ||
        (after['cycles'] as int) < (before['cycles'] as int) ||
        (after['kernel100ns'] as int) < (before['kernel100ns'] as int) ||
        (after['user100ns'] as int) < (before['user100ns'] as int)) {
      throw StateError('Thread counter regressed or thread changed');
    }
    stdout.writeln(
      jsonEncode({
        'verified': true,
        'before': before,
        'after': after,
        'realAlgorithmMeasured': false,
        'cyclesAreNotElapsedTime': true,
      }),
    );
  } finally {
    observer.close();
  }
}
