import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/data/window_appearance_preferences.dart';
import 'package:bandu_reader/ui/window_appearance.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Controller/channel tests only: no widget tree, frame pumping or native window.
class _MemoryPreferences extends WindowAppearancePreferences {
  _MemoryPreferences({this.pendingLoad}) : super(Directory.systemTemp);

  final Completer<WindowAppearanceSettings>? pendingLoad;
  WindowAppearanceSettings stored = const WindowAppearanceSettings(
    backgroundOpacity: .4,
    fontOpacity: .7,
  );
  int saves = 0;

  @override
  Future<WindowAppearanceSettings> load() async =>
      pendingLoad == null ? stored : await pendingLoad!.future;

  @override
  Future<void> save(WindowAppearanceSettings value) async {
    value.validate();
    stored = value;
    saves++;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.bandu/window-appearance');
  const codec = StandardMethodCodec();
  final controllers = <WindowAppearanceController>[];
  final calls = <MethodCall>[];
  late Future<Object?> Function(MethodCall) native;

  WindowAppearanceController create([_MemoryPreferences? preferences]) {
    final controller = WindowAppearanceController(
      preferences ?? _MemoryPreferences(),
    );
    controllers.add(controller);
    return controller;
  }

  void dispose(WindowAppearanceController controller) {
    controllers.remove(controller);
    controller.dispose();
  }

  Future<void> event(Object? value) =>
      binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(MethodCall('windowStateChanged', value)),
        (_) {},
      );

  setUp(() {
    calls.clear();
    native = (call) async => switch (call.method) {
      'setTransparencyEnabled' || 'setCustomFrameEnabled' => true,
      'getWindowState' => {'customFrame': true, 'maximized': false},
      _ => null,
    };
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      calls.add(call);
      return native(call);
    });
  });

  tearDown(() {
    for (final controller in controllers) {
      controller.dispose();
    }
    controllers.clear();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
  });

  group('Windows custom-frame controller', () {
    test(
      'loads appearance only after native transparency is available',
      () async {
        final controller = create();
        await Future.wait([controller.initialize(), controller.initialize()]);
        expect(calls.map((call) => call.method), [
          'setTransparencyEnabled',
          'setCustomFrameEnabled',
          'getWindowState',
        ]);
        expect(calls.take(2).every((call) => call.arguments == true), isTrue);
        expect(controller.ready, isTrue);
        expect(controller.supported, isTrue);
        expect(controller.customFrameEnabled, isTrue);
        expect(controller.settings.backgroundOpacity, .4);
        expect(controller.settings.fontOpacity, .7);
      },
    );

    test(
      'transparency failure retains opaque appearance and native frame',
      () async {
        native = (_) async =>
            throw PlatformException(code: 'composition-unavailable');
        final controller = create();
        await controller.initialize();
        await controller.windowAction('close');
        expect(calls.map((call) => call.method), ['setTransparencyEnabled']);
        expect(controller.ready, isTrue);
        expect(controller.supported, isFalse);
        expect(controller.customFrameEnabled, isFalse);
        expect(controller.settings.backgroundOpacity, 1);
        expect(controller.settings.fontOpacity, 1);
        expect(controller.error, isNotNull);
      },
    );

    test(
      'custom frame failure preserves the native title bar and saved opacity',
      () async {
        native = (call) async {
          if (call.method == 'setCustomFrameEnabled') {
            throw PlatformException(code: 'frame-unavailable');
          }
          return true;
        };
        final controller = create();
        await controller.initialize();
        await controller.windowAction('minimize');
        expect(calls.map((call) => call.method), [
          'setTransparencyEnabled',
          'setCustomFrameEnabled',
        ]);
        expect(controller.ready, isTrue);
        expect(controller.supported, isTrue);
        expect(controller.customFrameEnabled, isFalse);
        expect(controller.settings.backgroundOpacity, .4);
        expect(controller.error, contains('保留系统标题栏'));
      },
    );

    test(
      'state query failure leaves the successfully installed caption usable',
      () async {
        native = (call) async {
          if (call.method == 'getWindowState') {
            throw PlatformException(code: 'state-unavailable');
          }
          return call.method.startsWith('set') ? true : null;
        };
        final controller = create();
        await controller.initialize();
        expect(controller.customFrameEnabled, isTrue);
        expect(controller.error, contains('仍可使用窗口按钮'));
        await controller.windowAction('toggleMaximize');
        expect(calls.last.method, 'toggleMaximize');
      },
    );

    test('native maximize and restore events update caption state', () async {
      final controller = create();
      await controller.initialize();
      var notifications = 0;
      controller.addListener(() => notifications++);
      await event({'customFrame': true, 'maximized': true});
      expect(controller.maximized, isTrue);
      await event({'maximized': false});
      expect(controller.maximized, isFalse);
      expect(controller.customFrameEnabled, isTrue);
      expect(notifications, 2);
      await event(null);
      await event('invalid');
      expect(notifications, 2);
      await event({'customFrame': false});
      await controller.windowAction('close');
      expect(controller.customFrameEnabled, isFalse);
      expect(calls.last.method, 'getWindowState');
    });

    test(
      'dispose while preferences load cannot steal the active event handler',
      () async {
        final waiting = Completer<WindowAppearanceSettings>();
        final stale = create(_MemoryPreferences(pendingLoad: waiting));
        final initializing = stale.initialize();
        var staleNotifications = 0;
        stale.addListener(() => staleNotifications++);
        dispose(stale);
        final active = create();
        await active.initialize();
        final callCount = calls.length;
        waiting.complete(const WindowAppearanceSettings());
        await initializing;
        await event({'customFrame': true, 'maximized': true});
        expect(calls.length, callCount);
        expect(active.maximized, isTrue);
        expect(staleNotifications, 0);
      },
    );

    test('dispose during native initialization prevents later frame setup or notifications', () async {
      final entered = Completer<void>();
      final result = Completer<Object?>();
      native = (_) {
        entered.complete();
        return result.future;
      };
      final controller = create();
      var notifications = 0;
      controller.addListener(() => notifications++);
      final initializing = controller.initialize();
      await entered.future;
      dispose(controller);
      result.complete(true);
      await initializing;
      await controller.windowAction('close');
      await event({'customFrame': true, 'maximized': true});
      expect(calls.map((call) => call.method), ['setTransparencyEnabled']);
      expect(notifications, 0);
      expect(controller.ready, isFalse);
    });

    test('disposing an older controller preserves the current native event listener', () async {
      final old = create();
      await old.initialize();
      final active = create();
      await active.initialize();
      dispose(old);
      await event({'customFrame': true, 'maximized': true});
      expect(active.maximized, isTrue);
    });

    test(
      'recovery restores visible defaults without losing window controls',
      () async {
        final preferences = _MemoryPreferences();
        final controller = create(preferences);
        await controller.initialize();
        await event({'customFrame': true, 'maximized': true});
        controller.preview(
          const WindowAppearanceSettings(backgroundOpacity: 0, fontOpacity: 0),
        );
        await controller.restoreDefaults();
        expect(controller.recoveryRevision, 1);
        expect(controller.settings.backgroundOpacity, 1);
        expect(controller.settings.fontOpacity, 1);
        expect(preferences.stored.backgroundOpacity, 1);
        expect(preferences.stored.fontOpacity, 1);
        expect(preferences.saves, 1);
        expect(controller.customFrameEnabled, isTrue);
        expect(controller.maximized, isTrue);
        await controller.windowAction('minimize');
        expect(calls.last.method, 'minimize');
      },
    );
  }, skip: !Platform.isWindows);
}
