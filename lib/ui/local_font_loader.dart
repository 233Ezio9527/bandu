import 'package:flutter/services.dart';

import '../core/local_font.dart';
import '../data/reader_store.dart';

typedef RegisterLocalFont = Future<void> Function(
  String family,
  Uint8List bytes,
);

/// Flutter exposes registration but no font-unload API. Keep only IDs in Dart
/// and bound the encoded font bytes admitted during this process lifetime.
/// Native glyph caches and total process RAM require separate measurement.
class LocalFontSession {
  LocalFontSession({
    RegisterLocalFont? register,
    this.limit = localFontSessionBytes,
  }) : _register = register ?? _engineRegister;
  static final shared = LocalFontSession();
  final RegisterLocalFont _register;
  final int limit;
  int _admitted = 0;
  int get admittedBytes => _admitted;
  final _loaded = <String>{}, _failed = <String>{};
  final _pending = <String, Future<void>>{};

  static Future<void> _engineRegister(String family, Uint8List bytes) async {
    final loader = FontLoader(family)
      ..addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
  }

  Future<void> ensure(ReaderStore store, String id) async {
    if (!isLocalFont(id) || _loaded.contains(id)) return;
    final existing = _pending[id];
    if (existing != null) return existing;
    if (_failed.contains(id)) throw StateError('此字体本次未能加载，请改用其他字体，或重启后重试');
    final entries = await store.localFonts();
    if (_loaded.contains(id)) return;
    final pending = _pending[id];
    if (pending != null) return pending;
    final entry = entries.where((f) => f.id == id).firstOrNull;
    if (entry == null) throw StateError('本地字体缺失，请重新导入或选择系统字体');
    if (entry.size > limit - _admitted) {
      throw StateError('本次运行加载的字体已达上限，请先保存并重启应用后使用此字体');
    }
    _admitted += entry.size;
    Future<void> run() async {
      try {
        final bytes = await store.localFontBytes(id);
        await _register(localFontFamily(id), bytes);
        _loaded.add(id);
      } catch (_) {
        // A failed native registration need not roll back native allocations.
        _failed.add(id);
        rethrow;
      } finally {
        _pending.remove(id);
      }
    }

    final job = run();
    _pending[id] = job;
    return job;
  }
}
