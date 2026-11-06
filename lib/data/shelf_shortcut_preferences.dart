import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'restore_paths.dart';

class ShelfShortcutSettings {
  const ShelfShortcutSettings({this.poseCycleLetter = 'R'});

  final String poseCycleLetter;

  /// A single unmodified letter leaves Escape, focus traversal, navigation,
  /// and system shortcuts available for their usual actions.
  static bool isValidLetter(String value) =>
      value.length == 1 &&
      value.codeUnitAt(0) >= 65 &&
      value.codeUnitAt(0) <= 90;

  void validate() {
    if (!isValidLetter(poseCycleLetter)) {
      throw ArgumentError.value(
        poseCycleLetter,
        'poseCycleLetter',
        '请选择 A–Z 字母',
      );
    }
  }
}

/// Device shortcuts follow the same root convention as shelf view preferences.
/// Activating a restored library retains the container's shortcut settings.
class ShelfShortcutPreferences {
  ShelfShortcutPreferences(Directory root) : root = _deviceRoot(root);

  final Directory root;
  static final _pending = <String, Future<void>>{};

  static Directory _deviceRoot(Directory root) =>
      p.basename(root.parent.path) == 'restored-libraries' &&
          RegExp(r'^restore-[A-Za-z0-9_-]{1,64}$')
              .hasMatch(p.basename(root.path))
      ? root.parent.parent
      : root;

  File get _file => File(p.join(root.path, 'device-shelf-shortcuts.json'));

  Future<T> _serial<T>(Future<T> Function() action) {
    var key = p.normalize(p.absolute(_file.path));
    if (Platform.isWindows) key = key.toLowerCase();
    final previous = _pending[key] ?? Future<void>.value();
    final result = previous.then<T>((_) => action());
    final settled = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _pending[key] = settled;
    settled.then<void>((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return result;
  }

  Future<ShelfShortcutSettings> load() => _serial(() async {
    try {
      verifyRestorePath(_file.path);
      if (!await _file.exists() || await _file.length() > 2048) {
        return const ShelfShortcutSettings();
      }
      final value = jsonDecode(await _file.readAsString());
      if (value is! Map || value['version'] != 1) {
        return const ShelfShortcutSettings();
      }
      final letter = value['poseCycleLetter'];
      if (letter is! String || !ShelfShortcutSettings.isValidLetter(letter)) {
        return const ShelfShortcutSettings();
      }
      return ShelfShortcutSettings(poseCycleLetter: letter);
    } catch (_) {
      return const ShelfShortcutSettings();
    }
  });

  Future<void> save(ShelfShortcutSettings value) => _serial(() async {
    value.validate();
    verifyRestorePath(_file.path);
    await root.create(recursive: true);
    final temporary = File(
      '${_file.path}.${DateTime.now().microsecondsSinceEpoch}.pending',
    );
    try {
      await temporary.writeAsString(
        jsonEncode({'version': 1, 'poseCycleLetter': value.poseCycleLetter}),
        flush: true,
      );
      await temporary.rename(_file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  });
}
