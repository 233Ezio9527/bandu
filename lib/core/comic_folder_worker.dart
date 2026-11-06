import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart' as zip;
import 'package:path/path.dart' as p;

import 'comic_source.dart';
import 'ingest_worker.dart' show ImportCancelled;

class ComicFolderProgress {
  const ComicFolderProgress(
    this.files,
    this.totalFiles,
    this.bytes,
    this.totalBytes, {
    this.scanning = false,
  });
  final int files, totalFiles, bytes, totalBytes;
  final bool scanning;
  String get description =>
      scanning ? '正在查找图片 · 已发现 $files 张' : '正在保存图片 · $files / $totalFiles 张';
}

/// Snapshot only regular images; never follow child links or modify the source.
class ComicFolderWorker {
  Isolate? _isolate;
  bool _cancelled = false, _started = false;
  void cancel() {
    _cancelled = true;
    _isolate?.kill(priority: Isolate.immediate);
  }

  Future<void> run(
    String directory,
    String destination, {
    void Function(ComicFolderProgress)? onProgress,
  }) async {
    if (_started) throw StateError('文件夹任务只能执行一次');
    _started = true;
    if (_cancelled) throw ImportCancelled();
    final messages = ReceivePort(), errors = ReceivePort();
    final done = Completer<void>();
    final stream = messages.listen((dynamic message) {
      if (done.isCompleted) return;
      if (message == null) {
        done.completeError(
          _cancelled ? ImportCancelled() : StateError('文件夹任务意外结束'),
        );
        return;
      }
      final m = message as Map;
      if (m['error'] != null) {
        done.completeError(FormatException(m['error'] as String));
      } else if (m['done'] == true) {
        _cancelled ? done.completeError(ImportCancelled()) : done.complete();
      } else {
        try {
          onProgress?.call(
            ComicFolderProgress(
              m['files'] as int,
              m['totalFiles'] as int,
              m['bytes'] as int,
              m['totalBytes'] as int,
              scanning: m['scanning'] as bool,
            ),
          );
        } catch (e, st) {
          _isolate?.kill(priority: Isolate.immediate);
          done.completeError(e, st);
        }
      }
    });
    final errorStream = errors.listen((dynamic value) {
      if (!done.isCompleted) done.completeError(StateError('$value'));
    });
    try {
      _isolate = await Isolate.spawn(
        _pack,
        [directory, destination, messages.sendPort],
        onExit: messages.sendPort,
        onError: errors.sendPort,
        errorsAreFatal: true,
      );
      if (_cancelled) _isolate!.kill(priority: Isolate.immediate);
      await done.future;
    } finally {
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      await stream.cancel();
      await errorStream.cancel();
      messages.close();
      errors.close();
    }
  }

  static Future<void> _pack(List<dynamic> args) async {
    final source = args[0] as String,
        target = args[1] as String,
        out = args[2] as SendPort;
    zip.OutputFileStream? output;
    try {
      final root = await Directory(source).resolveSymbolicLinks();
      final entries = <(String, String, FileStat)>[];
      var scanned = 0, total = 0, copied = 0, bytes = 0;
      final clock = Stopwatch()..start();
      void report(bool scan, {bool force = false}) {
        if (!force && clock.elapsedMilliseconds < 100) return;
        out.send({
          'files': scan ? entries.length : copied,
          'totalFiles': entries.length,
          'bytes': bytes,
          'totalBytes': total,
          'scanning': scan,
        });
        clock.reset();
      }

      await for (final node in Directory(
        root,
      ).list(recursive: true, followLinks: false)) {
        if (++scanned > 100000) {
          throw const FormatException('图片文件夹条目超过 100000，请拆分目录后导入');
        }
        if (node is! File) continue;
        final relative = p
            .relative(node.path, from: root)
            .replaceAll('\\', '/');
        if (!comicImageName(relative)) continue;
        if (!p.isWithin(root, p.absolute(node.path)) ||
            relative.length > 4096 ||
            relative.contains(':') ||
            RegExp(r'[\x00-\x1f]').hasMatch(relative)) {
          throw const FormatException('图片文件名或路径暂不支持');
        }
        final stat = await node.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        entries.add((node.path, relative, stat));
        total += stat.size;
        report(true);
      }
      if (entries.isEmpty) throw const FormatException('文件夹没有可导入的图片');
      entries.sort((a, b) => naturalPageCompare(a.$2, b.$2));
      report(false, force: true);
      output = zip.OutputFileStream(target);
      final encoder = zip.ZipEncoder()..startEncode(output, level: 0);
      for (final entry in entries) {
        final input = zip.InputFileStream(entry.$1, bufferSize: 65536);
        try {
          if (input.length != entry.$3.size) {
            throw const FormatException('图片在导入过程中发生变化，请重试');
          }
          final file = zip.ArchiveFile.stream(entry.$2, input)
            ..lastModTime = 315532800
            ..compression = zip.CompressionType.none;
          encoder.add(file);
          final after = await File(entry.$1).stat();
          if (after.size != entry.$3.size ||
              after.modified != entry.$3.modified) {
            throw const FormatException('图片在导入过程中发生变化，请重试');
          }
          copied++;
          bytes += entry.$3.size;
          report(false);
        } finally {
          input.closeSync();
        }
      }
      encoder.endEncode();
      output.closeSync();
      output = null;
      report(false, force: true);
      out.send({'done': true});
    } catch (e) {
      out.send({'error': '$e'});
    } finally {
      output?.closeSync();
    }
  }
}
