import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'shelf_repository.dart';
import 'restore_paths.dart';

class ShelfViewSettings {
  const ShelfViewSettings({
    this.list = false,
    this.realistic = true,
    this.order = ShelfOrder.manual,
    this.contentType,
  });
  final bool list;
  final bool realistic;
  final ShelfOrder order;
  final String? contentType;
}

/// Device view state is deliberately outside the portable database. Managed
/// restored libraries share their container's preference file on this device.
class ShelfViewPreferences {
  ShelfViewPreferences(Directory root) : root = _deviceRoot(root);
  final Directory root;
  static final _pending = <String, Future<void>>{};

  /// Routes and restored libraries sharing one device file must see the same
  /// read/write order. Failed operations report to their caller without
  /// preventing a later preference change, and unrelated devices stay free.
  Future<T> _serial<T>(Future<T> Function() action) {
    var key = p.normalize(p.absolute(_file.path));
    if (Platform.isWindows) {
      key = key.toLowerCase();
    }
    final previous = _pending[key] ?? Future<void>.value();
    final result = previous.then<T>((_) => action());
    final settled = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _pending[key] = settled;
    settled.then<void>((_) {
      if (identical(_pending[key], settled)) {
        _pending.remove(key);
      }
    });
    return result;
  }

  static Directory _deviceRoot(Directory root) =>
      p.basename(root.parent.path) == 'restored-libraries' &&
          RegExp(r'^restore-[A-Za-z0-9_-]{1,64}$')
              .hasMatch(p.basename(root.path))
      ? root.parent.parent
      : root;
  File get _file => File(p.join(root.path, 'device-shelf-view.json'));

  Future<ShelfViewSettings> load() => _serial(() async {
    try {
      verifyRestorePath(_file.path);
      if (!await _file.exists() || await _file.length() > 2048) {
        return const ShelfViewSettings();
      }
      final value = jsonDecode(await _file.readAsString());
      if (value is! Map ||
          value['version'] != 1 ||
          value['list'] is! bool ||
          value['realistic'] != null && value['realistic'] is! bool ||
          value['order'] is! String ||
          !ShelfOrder.values.map((e) => e.name).contains(value['order']) ||
          value['contentType'] != null &&
              !shelfContentTypes.contains(value['contentType'])) {
        return const ShelfViewSettings();
      }
      return ShelfViewSettings(
        list: value['list'] as bool,
        realistic: value['realistic'] as bool? ?? true,
        order: ShelfOrder.values.firstWhere((e) => e.name == value['order']),
        contentType: value['contentType'] as String?,
      );
    } catch (_) {
      return const ShelfViewSettings();
    }
  });

  Future<void> save(ShelfViewSettings value) => _serial(() async {
    verifyRestorePath(_file.path);
    if (value.contentType != null &&
        !shelfContentTypes.contains(value.contentType)) {
      throw ArgumentError('书架分类无效');
    }
    await root.create(recursive: true);
    final temporary = File(
      '${_file.path}.${DateTime.now().microsecondsSinceEpoch}.pending',
    );
    try {
      await temporary.writeAsString(
        jsonEncode({
          'version': 1,
          'list': value.list,
          'realistic': value.realistic,
          'order': value.order.name,
          'contentType': value.contentType,
        }),
        flush: true,
      );
      await temporary.rename(_file.path);
    } finally {
      if (await temporary.exists()) {
        await temporary.delete();
      }
    }
  });
}
