import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Receives OS file drops only; Flutter's internal book drags stay untouched.
/// [onPaths] must finish reading/importing every path before its future returns.
/// Android's temporary copies and URI grants are released after that reply.
class ShelfFileDrop extends StatefulWidget {
  const ShelfFileDrop({
    super.key,
    required this.child,
    required this.enabled,
    required this.onPaths,
  });

  final Widget child;
  final bool enabled;
  final Future<void> Function(List<String>) onPaths;

  @override
  State<ShelfFileDrop> createState() => _ShelfFileDropState();
}

class _ShelfFileDropState extends State<ShelfFileDrop>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('dev.bandu/shelf-file-drop');
  static const _extensions = {'.txt', '.md', '.epub', '.pdf', '.zip', '.cbz'};
  static _ShelfFileDropState? _owner;
  final _region = GlobalKey();
  bool _hover = false, _processing = false, _preparing = false;
  bool _routeCurrent = false, _scheduled = false;
  Map<String, Object>? _lastSent;
  bool get _supported => Platform.isWindows || Platform.isAndroid;
  bool get _foreground {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    // Windows receives Explorer drags while the app lacks keyboard focus.
    return lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
  }

  bool get _canReceive =>
      mounted &&
      identical(_owner, this) &&
      widget.enabled &&
      _routeCurrent &&
      _foreground;
  bool get _active => _canReceive && !_processing && !_preparing;

  @override
  void initState() {
    super.initState();
    if (!_supported) return;
    _owner = this;
    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler(_handle);
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _handle(MethodCall call) async {
    if (!mounted || !identical(_owner, this)) return;
    if (call.method == 'hover') {
      final hover = call.arguments == true && _active;
      if (_hover != hover) setState(() => _hover = hover);
    } else if (call.method == 'preparing') {
      setState(() {
        _preparing = call.arguments == true;
        _hover = false;
      });
      _scheduleBounds();
    } else if (call.method == 'error') {
      setState(() {
        _preparing = false;
        _hover = false;
      });
      _message('拖入的文件暂时无法读取，请使用“导入书籍”重试。');
      _scheduleBounds();
    } else if (call.method == 'drop') {
      if (!_canReceive || _processing) {
        setState(() => _preparing = false);
        return;
      }
      setState(() {
        _processing = true;
        _preparing = false;
        _hover = false;
      });
      _scheduleBounds();
      try {
        final raw = call.arguments;
        if (raw is! List) return;
        final accepted = <String>[];
        final seen = <String>{};
        for (final value in raw) {
          if (value is! String ||
              !p.isAbsolute(value) ||
              !_extensions.contains(p.extension(value).toLowerCase())) {
            continue;
          }
          final path = p.normalize(value);
          final identity = Platform.isWindows ? path.toLowerCase() : path;
          if (!seen.add(identity)) continue;
          try {
            if (await FileSystemEntity.type(path) ==
                FileSystemEntityType.file) {
              accepted.add(path);
            }
          } on FileSystemException {
            // An inaccessible source is skipped along with unsupported inputs.
          }
        }
        if (!mounted || !_canReceive) return;
        if (accepted.isEmpty) {
          _message('请拖入 TXT、MD、EPUB、PDF、ZIP 或 CBZ 文件。');
          return;
        }
        await widget.onPaths(List.unmodifiable(accepted));
      } catch (_) {
        _message('拖放导入未完成，请使用“导入书籍”重试。');
      } finally {
        if (mounted) {
          setState(() => _processing = false);
          _scheduleBounds();
        }
      }
    }
  }

  void _scheduleBounds() {
    if (!_supported || _scheduled || !mounted) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted && identical(_owner, this)) unawaited(_publishBounds());
    });
  }

  Future<void> _publishBounds() async {
    final box = _region.currentContext?.findRenderObject();
    final available = _active && box is RenderBox && box.hasSize;
    final data = <String, Object>{'enabled': available};
    if (available) {
      final scale = View.of(context).devicePixelRatio;
      final origin = box.localToGlobal(Offset.zero);
      final end = box.localToGlobal(box.size.bottomRight(Offset.zero));
      data.addAll({
        'left': origin.dx * scale,
        'top': origin.dy * scale,
        'right': end.dx * scale,
        'bottom': end.dy * scale,
      });
    }
    if (_lastSent?.toString() == data.toString()) return;
    _lastSent = data;
    try {
      await _channel.invokeMethod<bool>('setTarget', data);
    } on MissingPluginException {
      // Existing file picking remains available on unsupported/test hosts.
    } on PlatformException {
      _lastSent = null;
    }
  }

  @override
  void didChangeMetrics() => _scheduleBounds();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_foreground && _hover && mounted) setState(() => _hover = false);
    _scheduleBounds();
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    if (_supported) {
      WidgetsBinding.instance.removeObserver(this);
      if (identical(_owner, this)) {
        _owner = null;
        _channel.setMethodCallHandler(null);
        unawaited(
          _channel
              .invokeMethod<bool>('setTarget', {'enabled': false})
              .catchError((Object _) => false),
        );
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _routeCurrent =
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        TickerMode.valuesOf(context).enabled;
    _scheduleBounds();
    final show = (_hover && _active) || (_preparing && _canReceive);
    final colors = Theme.of(context).colorScheme;
    return Stack(
      key: _region,
      children: [
        AbsorbPointer(absorbing: _preparing, child: widget.child),
        if (show)
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.surface.withValues(
                    alpha: colors.surface.a * .92,
                  ),
                  border: Border.all(color: colors.primary, width: 1.5),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.drive_folder_upload_outlined,
                          size: 40,
                          color: colors.primary,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _preparing ? '正在准备文件…' : '松开以导入书籍',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'TXT · MD · EPUB · PDF · ZIP · CBZ',
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
