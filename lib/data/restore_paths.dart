import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Check every existing ancestor before creating/opening restore files. This
/// rejects both file symlinks and Windows directory junctions, including a
/// link above an otherwise ordinary final file.
void verifyRestorePath(String path) {
  var current = p.normalize(p.absolute(path));
  while (true) {
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw const FormatException('恢复路径包含链接，当前书库保留');
    }
    if (type != FileSystemEntityType.notFound) {
      final resolved = type == FileSystemEntityType.directory
          ? Directory(current).resolveSymbolicLinksSync()
          : File(current).resolveSymbolicLinksSync();
      if (!p.equals(p.normalize(resolved), current)) {
        throw const FormatException('恢复路径包含目录联接，当前书库保留');
      }
    }
    final parent = p.dirname(current);
    if (p.equals(parent, current)) break;
    current = parent;
  }
}

final _activationTails = <String, Completer<void>>{};

class LibraryActivationLock {
  LibraryActivationLock._(this._file, this._release);
  final RandomAccessFile _file;
  final void Function() _release;
  bool _closed = false;
  Future<void> unlock() => _file.unlock();
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _file.close();
    } finally {
      _release();
    }
  }
}

Future<LibraryActivationLock> lockLibraryActivation(Directory container) async {
  final path = p.join(container.path, 'library-activation.lock');
  verifyRestorePath(path);
  final key = p.normalize(p.absolute(path)).toLowerCase();
  final previous = _activationTails[key];
  final finished = Completer<void>();
  _activationTails[key] = finished;
  void release() {
    if (!finished.isCompleted) finished.complete();
    if (identical(_activationTails[key], finished)) {
      _activationTails.remove(key);
    }
  }

  RandomAccessFile? file;
  try {
    await previous?.future;
    verifyRestorePath(path);
    file = await File(path).open(mode: FileMode.append);
    final watch = Stopwatch()..start();
    while (true) {
      try {
        await file.lock(FileLock.exclusive);
        return LibraryActivationLock._(file, release);
      } on FileSystemException catch (error) {
        if (!const {11, 13, 33, 35}.contains(error.osError?.errorCode) ||
            watch.elapsed > const Duration(seconds: 30)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
  } catch (error, stack) {
    try {
      await file?.close();
    } catch (_) {
      // Closing must not replace the original acquisition failure.
    } finally {
      release();
    }
    Error.throwWithStackTrace(error, stack);
  }
}
