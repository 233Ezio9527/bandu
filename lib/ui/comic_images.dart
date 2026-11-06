import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

import '../core/comic_source.dart';

final _comicJobs = <Future<void>>{};
int _activeDecodes = 0;
final _decodeQueue = <Completer<void>>[];
Future<T> _boundedImageTask<T>(Future<T> Function() work) async {
  if (_activeDecodes >= 2) {
    final turn = Completer<void>();
    _decodeQueue.add(turn);
    await turn.future;
  } else {
    _activeDecodes++;
  }
  try {
    return await work();
  } finally {
    if (_decodeQueue.isEmpty) {
      _activeDecodes--;
    } else {
      _decodeQueue.removeAt(0).complete();
    }
  }
}

Future<void> waitForComicImages() async {
  while (_comicJobs.isNotEmpty) {
    await Future.wait(_comicJobs.toList());
  }
}

class ComicImage {
  const ComicImage(this.file, this.width, this.height);
  final File file;
  final int width, height;
  int decodeWidth(
    double logicalWidth,
    double ratio, {
    required bool android,
    double zoom = 1,
  }) {
    final pixels = android ? 8000000 : 12000000;
    final scale = math.min(
      1.0,
      math.min(
        (logicalWidth * ratio * zoom).clamp(1, 4096) / width,
        math.min(16384 / height, math.sqrt(pixels / (width * height))),
      ),
    );
    return math.max(1, (width * scale).floor());
  }
}

/// A reader session owns a small disk cache. Only its own directory is removed.
class ComicImageCache {
  ComicImageCache(this.source);
  final String source;
  Directory? _directory;
  Future<Directory>? _creating;
  final _images = <int, Future<ComicImage>>{};
  final _pending = <Future<void>>{};
  Set<int> _keep = {};
  bool _closed = false;
  bool _scoped = false;
  Future<void>? _closing;
  int _generation = 0;
  Future<void> _trimming = Future.value();

  Future<Directory> _root() => _creating ??= () async {
    final parent = Directory(
      p.join(File(source).parent.path, '.bandu-comic-cache'),
    );
    if (await FileSystemEntity.type(parent.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw StateError('漫画缓存目录不能是链接');
    }
    await parent.create(recursive: true);
    final book = Directory(p.join(parent.path, p.basename(source)));
    if (await FileSystemEntity.type(book.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw StateError('漫画缓存目录不能是链接');
    }
    await book.create();
    final dir = await book.createTemp('session-');
    _directory = dir;
    return dir;
  }();

  Future<ComicImage> load(ComicPageRef page) {
    if (_closed) return Future.error(StateError('漫画阅读已关闭'));
    final cached = _images.remove(page.ordinal);
    if (cached != null) {
      _images[page.ordinal] = cached;
      return cached;
    }
    late final Future<ComicImage> job;
    job = _boundedImageTask(() => _read(page));
    _images[page.ordinal] = job;
    final settled = job.then<void>(
      (_) {},
      onError: (Object error, StackTrace _) {
        if (error is _ComicImageUnused &&
            identical(_images[page.ordinal], job)) {
          _images.remove(page.ordinal);
        }
      },
    );
    _pending.add(settled);
    _comicJobs.add(settled);
    unawaited(
      settled.whenComplete(() {
        _pending.remove(settled);
        _comicJobs.remove(settled);
        if (!_closed) unawaited(_trim());
      }),
    );
    return job;
  }

  Future<ComicImage> _read(ComicPageRef page) async {
    if (!_wanted(page.ordinal)) throw const _ComicImageUnused();
    final root = await _root();
    if (!_wanted(page.ordinal)) throw const _ComicImageUnused();
    final file = File(
      p.join(
        root.path,
        '${page.ordinal}-${_generation++}${p.posix.extension(page.name).toLowerCase()}',
      ),
    );
    var published = false;
    try {
      await extractComicPageInWorker(source, page, file.path);
      if (!_wanted(page.ordinal)) throw const _ComicImageUnused();
      final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      ui.ImageDescriptor? descriptor;
      try {
        descriptor = await ui.ImageDescriptor.encoded(buffer);
        final width = descriptor.width, height = descriptor.height;
        if (width < 1 ||
            height < 1 ||
            width * height > 64000000 ||
            width > 65535 ||
            height > 65535) {
          throw const FormatException('此页图片尺寸过大，原图保留，可继续阅读其他页');
        }
        published = true;
        return ComicImage(file, width, height);
      } finally {
        descriptor?.dispose();
        buffer.dispose();
      }
    } finally {
      if (!published) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  bool _wanted(int ordinal) =>
      !_closed && (!_scoped || _keep.contains(ordinal));

  void keep(Set<int> pages) {
    _scoped = true;
    _keep = pages;
    unawaited(_trim());
  }

  Future<void> _trim() => _trimming = _trimming.then((_) => _trimNow());
  Future<void> _trimNow() async {
    final excess = _images.keys.where((k) => !_keep.contains(k)).toList();
    while (_images.length > 8 && excess.isNotEmpty && !_closed) {
      final index = excess.removeAt(0);
      final candidate = _images.remove(index);
      if (candidate == null) continue;
      try {
        final image = await candidate;
        if (_keep.contains(index) && !_images.containsKey(index) && !_closed) {
          _images[index] = candidate;
          continue;
        }
        await FileImage(image.file).evict();
        if (await image.file.exists()) await image.file.delete();
      } catch (_) {
        /* Cache cleanup can be retried when the session closes. */
      }
    }
  }

  Future<void> retry(int ordinal) async {
    final previous = _images.remove(ordinal);
    if (previous != null) {
      try {
        final image = await previous;
        await FileImage(image.file).evict();
        if (await image.file.exists()) await image.file.delete();
      } catch (_) {}
    }
    final root = _directory;
    if (root != null) {
      await for (final file in root.list(followLinks: false)) {
        if (file is File && p.basename(file.path).startsWith('$ordinal-')) {
          await file.delete();
        }
      }
    }
  }

  Future<void> close() {
    if (_closing != null) return _closing!;
    final job = _closing = _close();
    final settled = job.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _comicJobs.add(settled);
    unawaited(settled.whenComplete(() => _comicJobs.remove(settled)));
    return job;
  }

  Future<void> _close() async {
    _closed = true;
    await Future.wait(_pending.toList());
    await _trimming;
    final root = _directory;
    if (root != null) {
      final parent = p.join(
        File(source).parent.path,
        '.bandu-comic-cache',
        p.basename(source),
      );
      if (!p.isWithin(p.absolute(parent), p.absolute(root.path)) ||
          await FileSystemEntity.type(parent, followLinks: false) ==
              FileSystemEntityType.link ||
          await FileSystemEntity.type(p.dirname(parent), followLinks: false) ==
              FileSystemEntityType.link ||
          await FileSystemEntity.type(root.path, followLinks: false) ==
              FileSystemEntityType.link) {
        throw StateError('缓存路径无效，未删除');
      }
      PaintingBinding.instance.imageCache.clear();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    }
    _images.clear();
  }
}

class _ComicImageUnused implements Exception {
  const _ComicImageUnused();
  @override
  String toString() => '此页加载已取消';
}
