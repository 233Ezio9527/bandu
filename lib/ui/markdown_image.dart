import 'dart:io';
import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/markdown_resources.dart';

/// Loads one bounded local image near the viewport, releasing encoded bytes
/// when it scrolls away. No remote ImageProvider is ever constructed.
class MarkdownImage extends StatefulWidget {
  const MarkdownImage({super.key, required this.access, required this.target});
  final MarkdownAssetAccess access;
  final String target;
  @override
  State<MarkdownImage> createState() => _MarkdownImageState();
}

class _MarkdownImageState extends State<MarkdownImage> {
  static Future<void>? _queue;
  ScrollPosition? _position;
  Future<MarkdownAsset>? _asset;
  bool _selecting = false;
  int _epoch = 0;
  String? _error;
  ImageProvider? _provider;
  MarkdownAsset? _displayed;
  void _evict() {
    final provider = _provider;
    _provider = null;
    _displayed = null;
    // MemoryImage keys retain encoded bytes as well as decoded pixels. Do not
    // leave either in the global cache after this image leaves the viewport.
    if (provider != null) unawaited(provider.evict());
  }

  @override
  void didUpdateWidget(MarkdownImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.access, widget.access) ||
        oldWidget.target != widget.target) {
      _epoch++;
      _asset = null;
      _evict();
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _position?.removeListener(_check);
    _position = Scrollable.maybeOf(context)?.position;
    _position?.addListener(_check);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  void _check() {
    if (!mounted) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final y = box.localToGlobal(Offset.zero).dy;
    final near =
        y + box.size.height > -200 &&
        y < MediaQuery.sizeOf(context).height + 200;
    if (near && _asset == null) {
      final token = ++_epoch;
      Future<MarkdownAsset> load() async {
        if (!mounted || token != _epoch) {
          return MarkdownAsset(widget.target, notice: '加载已取消');
        }
        return widget.access.load(widget.target);
      }

      final previous = _queue;
      final future = previous == null
          ? load()
          : previous.then<MarkdownAsset>((_) => load());
      final pending = future.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      );
      _queue = pending;
      unawaited(
        pending.then<void>((_) {
          // Drop the completed tail, including its async zone and closures.
          if (identical(_queue, pending)) _queue = null;
        }),
      );
      setState(() {
        _asset = future;
      });
    } else if (!near && _asset != null && !_selecting) {
      _epoch++;
      _evict();
      setState(() => _asset = null);
    }
  }

  Future<void> _select() async {
    if (_selecting) return;
    setState(() {
      _selecting = true;
      _error = null;
    });
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'],
        withData: false,
        withReadStream: true,
      );
      if (!mounted || picked == null) return;
      final file = picked.files.single;
      final source =
          file.readStream ??
          (file.path == null ? null : File(file.path!).openRead());
      if (source == null) throw StateError('无法读取所选图片');
      await widget.access.replace(
        widget.target,
        file.name,
        source,
        cancelled: () => !mounted,
      );
      if (mounted) {
        setState(() {
          _asset = widget.access.load(widget.target);
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () =>
              _error = error is FormatException ? error.message : '图片未能收录，请重试',
        );
      }
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => SizedBox(
      height: math.min(
        constraints.maxWidth / .75,
        MediaQuery.sizeOf(context).height * .78,
      ),
      child: _asset == null
          ? null
          : FutureBuilder<MarkdownAsset>(
              future: _asset,
              builder: (context, snapshot) {
                final asset = snapshot.data;
                if (asset?.bytes != null) {
                  if (!identical(_displayed, asset)) _evict();
                  final provider = ResizeImage(
                    MemoryImage(asset!.bytes!),
                    width: 1024,
                    height: 1536,
                    policy: ResizeImagePolicy.fit,
                    allowUpscaling: false,
                  );
                  _displayed = asset;
                  _provider = provider;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: InkWell(
                            onTap: () => showDialog<void>(
                              context: context,
                              builder: (context) => Dialog(
                                child: Stack(
                                  children: [
                                    Positioned.fill(
                                      child: InteractiveViewer(
                                        minScale: .5,
                                        maxScale: 4,
                                        child: Image(
                                          image: provider,
                                          fit: BoxFit.contain,
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      right: 0,
                                      top: 0,
                                      child: IconButton(
                                        tooltip: '关闭图片',
                                        onPressed: () => Navigator.pop(context),
                                        icon: const Icon(Icons.close),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            child: Image(
                              image: provider,
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) =>
                                  _missing('图片解码失败，请重新选择'),
                            ),
                          ),
                        ),
                        Positioned(
                          right: 0,
                          top: 0,
                          child: IconButton(
                            tooltip: '更换图片',
                            onPressed: _selecting ? null : _select,
                            icon: const Icon(Icons.edit_outlined),
                          ),
                        ),
                        if (_error != null)
                          Positioned(
                            left: 8,
                            bottom: 0,
                            right: 8,
                            child: Material(child: Text(_error!)),
                          ),
                      ],
                    ),
                  );
                }
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: Text('图片加载中…'));
                }
                return _missing(_error ?? asset?.notice ?? '图片暂无法读取');
              },
            ),
    ),
  );
  Widget _missing(String notice) => Center(
    child: SingleChildScrollView(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.image_not_supported_outlined),
            const SizedBox(height: 8),
            Text(_error ?? notice, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _selecting ? null : _select,
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(_selecting ? '收录中…' : '选择本地图片'),
            ),
          ],
        ),
      ),
    ),
  );
  @override
  void dispose() {
    _epoch++;
    _evict();
    _position?.removeListener(_check);
    super.dispose();
  }
}
