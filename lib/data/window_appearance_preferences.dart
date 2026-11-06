import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'restore_paths.dart';

/// Device appearance is independent of the selected book and portable library.
class WindowAppearanceSettings {
  const WindowAppearanceSettings({
    this.backgroundOpacity = 1,
    this.fontOpacity = 1,
  });

  final double backgroundOpacity;
  final double fontOpacity;

  void validate() {
    for (final value in [backgroundOpacity, fontOpacity]) {
      if (!value.isFinite || value < 0 || value > 1) {
        throw ArgumentError.value(value, 'opacity', '有效范围为 0–1');
      }
    }
  }
}

class WindowAppearancePreferences {
  WindowAppearancePreferences(Directory root)
    : root =
          p.basename(root.parent.path) == 'restored-libraries' &&
              RegExp(r'^restore-[A-Za-z0-9_-]{1,64}$')
                  .hasMatch(p.basename(root.path))
          ? root.parent.parent
          : root;

  final Directory root;
  static final _pending = <String, Future<void>>{};
  File get _file => File(p.join(root.path, 'device-window-appearance.json'));

  Future<T> _serial<T>(Future<T> Function() action) {
    var key = p.normalize(p.absolute(_file.path));
    if (Platform.isWindows) key = key.toLowerCase();
    final result = (_pending[key] ?? Future<void>.value()).then(
      (_) => action(),
    );
    final settled = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _pending[key] = settled;
    settled.then((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return result;
  }

  Future<WindowAppearanceSettings> load() => _serial(() async {
    try {
      verifyRestorePath(_file.path);
      if (!await _file.exists() || await _file.length() > 2048) {
        return const WindowAppearanceSettings();
      }
      final data = jsonDecode(await _file.readAsString());
      if (data is! Map ||
          data['version'] != 1 ||
          data['backgroundOpacity'] is! num ||
          data['fontOpacity'] is! num) {
        return const WindowAppearanceSettings();
      }
      final value = WindowAppearanceSettings(
        backgroundOpacity: (data['backgroundOpacity'] as num).toDouble(),
        fontOpacity: (data['fontOpacity'] as num).toDouble(),
      );
      value.validate();
      return value;
    } catch (_) {
      return const WindowAppearanceSettings();
    }
  });

  Future<void> save(WindowAppearanceSettings value) => _serial(() async {
    value.validate();
    verifyRestorePath(_file.path);
    await root.create(recursive: true);
    final temporary = File(
      '${_file.path}.${DateTime.now().microsecondsSinceEpoch}.pending',
    );
    try {
      await temporary.writeAsString(
        jsonEncode({
          'version': 1,
          'backgroundOpacity': value.backgroundOpacity,
          'fontOpacity': value.fontOpacity,
        }),
        flush: true,
      );
      await temporary.rename(_file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  });
}
