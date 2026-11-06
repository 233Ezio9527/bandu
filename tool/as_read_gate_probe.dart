import 'dart:convert';
import 'dart:io';

// This standalone next-stage probe deliberately uses the frozen Flutter test
// package config, without resolving or changing the release build's packages.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';

// Resolve the authoring source, not the older isolated build's package root.
// ignore: avoid_relative_lib_imports
import '../lib/core/as_read_gate.dart';

void check(bool value, String message) {
  if (!value) throw StateError(message);
}

void main() {
  var passed = 0;
  fakeAsync((clock) {
    var calls = 0;
    final gate = AsReadGate(() => calls++);
    gate.update(active: true, idle: true, candidate: false);
    clock.elapse(const Duration(seconds: 2));
    gate.update(active: true, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 7));
    check(calls == 0, 'Read dwell must not start parsing');
    clock.elapse(const Duration(seconds: 1));
    check(calls == 1, 'Idle deadline must remain tied to last movement');
    gate.update(active: true, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 30));
    check(calls == 1, 'Identical candidate must not be emitted twice');
    gate.dispose();
    passed++;
  });
  fakeAsync((clock) {
    var calls = 0;
    final gate = AsReadGate(() => calls++);
    gate.update(active: true, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 9));
    gate.update(active: true, idle: false, candidate: true);
    clock.elapse(const Duration(seconds: 20));
    check(calls == 0, 'Movement must prevent dispatch');
    gate.update(active: true, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 9));
    check(calls == 0, 'Movement must reset the entire deadline');
    clock.elapse(const Duration(seconds: 1));
    check(calls == 1, 'Stopped movement should eventually qualify');
    gate.dispose();
    passed++;
  });
  fakeAsync((clock) {
    var calls = 0;
    final gate = AsReadGate(() => calls++);
    gate.update(active: true, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 9));
    gate.update(active: false, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 60));
    check(calls == 0, 'Paused or backgrounded work cannot wake itself');
    gate.update(active: true, idle: true, candidate: true);
    clock.elapse(const Duration(seconds: 5));
    gate.dispose();
    clock.elapse(const Duration(seconds: 60));
    gate.update(active: true, idle: true, candidate: true);
    check(calls == 0, 'Disposed work must stay cancelled');
    passed++;
  });
  fakeAsync((clock) {
    var calls = 0;
    final gate = AsReadGate(() => calls++);
    gate.update(active: true, idle: true, candidate: false);
    clock.elapse(const Duration(seconds: 12));
    check(calls == 0, 'Idle alone does not supply read evidence');
    gate.update(active: true, idle: true, candidate: true);
    check(calls == 1, 'Late local evidence need not wait another ten seconds');
    gate.dispose();
    passed++;
  });
  stdout.writeln(
    jsonEncode({
      'verified': true,
      'scenarios': passed,
      'realApiCalls': 0,
      'clock': 'fake_async',
      'readerWiring':
          'controller integrated in 0.28; this probe verifies timing only',
    }),
  );
}
