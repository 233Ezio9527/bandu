import 'dart:async';

import 'package:bandu_reader/ui/volume_page_keys.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

class _Fixture {
  static const channel = MethodChannel('dev.bandu/volume_pages');
  final calls = <MethodCall>[];
  final controllers = <VolumePageKeys>[];
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  Future<Object?> Function(MethodCall)? handler;
  _Fixture() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expectSync(call.method, 'setEnabled');
      calls.add(call);
      return handler?.call(call);
    });
  }
  VolumePageKeys create(
    bool Function() available,
    Future<void> Function(int) onTurn, {
    bool android = true,
    ValueChanged<String>? onError,
  }) {
    final controller = VolumePageKeys(
      available: available,
      onTurn: onTurn,
      android: android,
      onError: onError,
    );
    controllers.add(controller);
    return controller;
  }

  bool get enabled => (calls.last.arguments as Map)['enabled'] == true;
  Future<void> waitEnabled(WidgetTester tester, bool value) => waitForRealUi(
    tester,
    () => calls.isNotEmpty && enabled == value,
    reason: 'Volume native channel did not reach enabled=$value',
  );
  Future<void> turn(WidgetTester tester, Object direction) async {
    var completed = false;
    Object? error;
    unawaited(
      binding.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('turn', direction),
            ),
            (_) {},
          )
          .then<void>(
            (_) => completed = true,
            onError: (Object value) {
              error = value;
              completed = true;
            },
          ),
    );
    await waitForRealUi(
      tester,
      () => completed,
      reason: 'Volume direction acknowledgement was not returned',
    );
    if (error != null) throw error!;
  }

  Future<void> close(WidgetTester tester) async {
    for (final controller in controllers.reversed) {
      controller.dispose();
    }
    await tester.pumpWidget(const SizedBox.shrink());
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    if (controllers.any((c) => c.supported)) {
      await waitEnabled(tester, false);
    }
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  }
}

void main() {
  testWidgets(
    'default disabled; explicit reader availability accepts only valid directions',
    (tester) async {
      final fixture = _Fixture(), turns = <int>[];
      var available = false;
      final keys = fixture.create(() => available, (direction) async {
        turns.add(direction);
      });
      try {
        await tester.pump();
        await fixture.waitEnabled(tester, false);
        expect(fixture.enabled, false);
        await fixture.turn(tester, 1);
        expect(turns, isEmpty);
        available = true;
        keys.update();
        await tester.pump();
        await fixture.waitEnabled(tester, true);
        expect(fixture.enabled, true);
        await fixture.turn(tester, 1);
        await fixture.turn(tester, -1);
        await fixture.turn(tester, 2);
        await fixture.turn(tester, '1');
        expect(turns, [1, -1]);
        available = false;
        keys.update();
        await tester.pump();
        await fixture.waitEnabled(tester, false);
        expect(fixture.enabled, false);
        await fixture.turn(tester, 1);
        expect(turns, [1, -1]);
      } finally {
        await fixture.close(tester);
      }
    },
  );
  testWidgets(
    'background and route hiding immediately deny incoming turns, resume needs reader availability',
    (tester) async {
      final fixture = _Fixture(), turns = <int>[];
      var visible = true;
      final keys = fixture.create(() => visible, (d) async {
        turns.add(d);
      });
      try {
        await tester.pump();
        await fixture.waitEnabled(tester, true);
        expect(fixture.enabled, true);
        fixture.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.paused,
        );
        await fixture.turn(tester, 1);
        await tester.pump();
        await fixture.waitEnabled(tester, false);
        expect(fixture.enabled, false);
        expect(turns, isEmpty);
        visible = false;
        fixture.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await fixture.turn(tester, 1);
        await fixture.waitEnabled(tester, false);
        expect(fixture.enabled, false);
        expect(turns, isEmpty);
        visible = true;
        keys.update();
        await tester.pump();
        await fixture.turn(tester, 1);
        expect(turns, [1]);
      } finally {
        await fixture.close(tester);
      }
    },
  );
  testWidgets(
    'editing a text field releases volume control until focus returns to reading',
    (tester) async {
      final fixture = _Fixture(), turns = <int>[];
      final focus = FocusNode();
      fixture.create(() => true, (d) async {
        turns.add(d);
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TextField(focusNode: focus)),
          ),
        );
        await tester.pump();
        await fixture.waitEnabled(tester, true);
        expect(fixture.enabled, true);
        focus.requestFocus();
        await tester.pumpAndSettle();
        await fixture.waitEnabled(tester, false);
        expect(fixture.enabled, false);
        await fixture.turn(tester, 1);
        expect(turns, isEmpty);
        focus.unfocus();
        await tester.pumpAndSettle();
        await fixture.waitEnabled(tester, true);
        expect(fixture.enabled, true);
        await fixture.turn(tester, 1);
        expect(turns, [1]);
      } finally {
        await fixture.close(tester);
        focus.dispose();
      }
    },
  );
  testWidgets(
    'disposing an old reader cannot clear or disable its replacement handler',
    (tester) async {
      final fixture = _Fixture(), oldTurns = <int>[], newTurns = <int>[];
      final old = fixture.create(() => true, (d) async {
        oldTurns.add(d);
      });
      try {
        await tester.pump();
        fixture.create(() => true, (d) async {
          newTurns.add(d);
        });
        old.dispose();
        await tester.pump();
        await fixture.waitEnabled(tester, true);
        expect(fixture.enabled, true);
        await fixture.turn(tester, 1);
        expect(oldTurns, isEmpty);
        expect(newTurns, [1]);
      } finally {
        await fixture.close(tester);
      }
    },
  );
  testWidgets(
    'late failed enable after disposal causes no stale error and drains a disable',
    (tester) async {
      final fixture = _Fixture(),
          pending = Completer<void>(),
          errors = <String>[];
      fixture.handler = (call) async {
        if ((call.arguments as Map)['enabled'] == true) {
          await pending.future;
        }
        return null;
      };
      final keys = fixture.create(
        () => true,
        (_) async {},
        onError: errors.add,
      );
      try {
        await tester.pump();
        await fixture.waitEnabled(tester, true);
        expect(fixture.enabled, true);
        keys.dispose();
        pending.completeError(PlatformException(code: 'synthetic-failure'));
        await tester.pump();
        await tester.pump();
        expect(errors, isEmpty);
        await fixture.waitEnabled(tester, false);
        expect(fixture.enabled, false);
      } finally {
        await fixture.close(tester);
      }
    },
  );
  testWidgets(
    'Windows construction does not bind or call the Android channel',
    (tester) async {
      final fixture = _Fixture();
      fixture.create(() => true, (_) async {}, android: false);
      try {
        await tester.pump();
        expect(fixture.calls, isEmpty);
      } finally {
        await fixture.close(tester);
      }
    },
  );
}
