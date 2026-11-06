import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Non-page failure proofs for activation publication and lock ownership.
const _prefix = 'bandu-activation-failure-proofs-';

enum _Fault { acquisitionAck, beforeRename, beforeRenameUnreadablePending }

final class _Io extends IOOverrides {
  _Io(this.root, this.fault);
  final Directory root;
  final _Fault fault;
  late final firstLockError = FileSystemException(
    'Synthetic first error after native lock actually succeeded',
    lock,
  );
  late final secondCloseError = FileSystemException(
    'Synthetic second error after native close actually succeeded',
    lock,
  );
  late final renameError = FileSystemException(
    'Synthetic rename failure before any native rename effect',
    markers,
  );
  late final pendingReadError = FileSystemException(
    'Synthetic unreadable pending proof after rejected rename',
    markers,
  );
  String? pendingPath, attemptedDestination, writtenPayload;
  bool nativeLockSucceeded = false, nativeCloseSucceeded = false;
  bool nativePendingWriteSucceeded = false, renameRejectedBeforeEffect = false;
  bool nativeRenameAttempted = false, pendingProofReadSucceeded = false;
  int closeAttempts = 0, pendingProofReadFailures = 0;
  String get lock => p.join(root.path, 'library-activation.lock');
  String get markers => p.join(root.path, 'library-activations');
  bool same(String a, String b) =>
      p.equals(p.normalize(p.absolute(a)), p.normalize(p.absolute(b)));
  bool isPending(String path) =>
      same(p.dirname(path), markers) &&
      RegExp(r'^[0-9]{1,19}\.pending$').hasMatch(p.basename(path));

  @override
  File createFile(String path) {
    final native = super.createFile(path);
    return same(path, lock) || isPending(path) ? _File(native, this) : native;
  }

  bool failProofRead(String path) =>
      fault == _Fault.beforeRenameUnreadablePending &&
      renameRejectedBeforeEffect &&
      isPending(path);
  Never throwProofRead() {
    pendingProofReadFailures++;
    throw pendingReadError;
  }
}

final class _File implements File {
  _File(this.native, this.io);
  final File native;
  final _Io io;
  @override
  String get path => native.path;
  @override
  String resolveSymbolicLinksSync() => native.resolveSymbolicLinksSync();
  @override
  Future<bool> exists() => native.exists();
  @override
  Future<int> length() => native.length();
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      native.create(recursive: recursive, exclusive: exclusive);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      native.delete(recursive: recursive);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    if (io.failProofRead(path)) io.throwProofRead();
    final opened = await native.open(mode: mode);
    return io.same(path, io.lock) && io.fault == _Fault.acquisitionAck
        ? _AcquisitionFile(opened, io)
        : opened;
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    final result = await native.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
    if (io.isPending(path)) {
      io.nativePendingWriteSucceeded = flush;
      io.pendingPath = path;
      io.writtenPayload = contents;
    }
    return result;
  }

  @override
  Future<File> rename(String newPath) async {
    if (io.isPending(path) && io.fault != _Fault.acquisitionAck) {
      // Deliberately BEFORE native.rename: this case proves no publication.
      io.renameRejectedBeforeEffect = true;
      io.attemptedDestination = newPath;
      throw io.renameError;
    }
    io.nativeRenameAttempted = true;
    return native.rename(newPath);
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    if (io.failProofRead(path)) io.throwProofRead();
    final value = await native.readAsString(encoding: encoding);
    if (io.isPending(path) && io.renameRejectedBeforeEffect) {
      io.pendingProofReadSucceeded = value == io.writtenPayload;
    }
    return value;
  }

  @override
  Future<Uint8List> readAsBytes() async {
    if (io.failProofRead(path)) io.throwProofRead();
    return native.readAsBytes();
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    if (io.failProofRead(path)) io.throwProofRead();
    return native.openRead(start, end);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected delegated File API: ${invocation.memberName}',
  );
}

final class _AcquisitionFile implements RandomAccessFile {
  _AcquisitionFile(this.native, this.io);
  final RandomAccessFile native;
  final _Io io;
  @override
  Future<RandomAccessFile> lock([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) async {
    await native.lock(mode, start, end);
    io.nativeLockSucceeded = true;
    throw io.firstLockError;
  }

  @override
  Future<RandomAccessFile> unlock([int start = 0, int end = -1]) =>
      native.unlock(start, end);
  @override
  Future<void> close() async {
    io.closeAttempts++;
    await native.close();
    io.nativeCloseSucceeded = true;
    throw io.secondCloseError;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected delegated RandomAccessFile API: ${invocation.memberName}',
  );
}

final class _Fixture {
  _Fixture(this.root);
  final Directory root;
  ReaderStore? _store;
  ReaderStore get store => _store!;
  late final LibraryBackup backup;
  late final BackupPreview preview;
  Future<void> prepare() async {
    final original = File(p.join(root.path, 'originals', 'synthetic.txt'));
    await original.parent.create();
    const text = 'Synthetic source for non-UI activation failure proofs.';
    await original.writeAsString(text, flush: true);
    _store = ReaderStore(File(p.join(root.path, 'reader.sqlite')));
    final book = await store.addBook('Synthetic book', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, text)]);
    await store.setState(book, 'ready');
    backup = LibraryBackup(store, root, root);
    final archive = await backup.create(
      Directory(p.join(root.path, 'backup-work')),
    );
    preview = await backup.inspect(archive);
  }

  Future<void> close() async {
    await _store?.close();
  }
}

Future<Object?> _capture(Future<void> operation) async {
  try {
    await operation;
    return null;
  } catch (error) {
    return error;
  }
}

void main() {
  late Directory root;
  late _Fixture fixture;
  setUp(() async {
    final temp = Directory(await Directory.systemTemp.resolveSymbolicLinks());
    root = await temp.createTemp(_prefix);
    fixture = _Fixture(root);
    await fixture.prepare();
  });
  tearDown(() async {
    try {
      await fixture.close();
    } finally {
      final temp = p.normalize(
        await Directory.systemTemp.resolveSymbolicLinks(),
      );
      final target = p.normalize(p.absolute(root.path));
      if (!p.equals(p.dirname(target), temp) ||
          !p.basename(target).startsWith(_prefix) ||
          !p.equals(p.normalize(await root.resolveSymbolicLinks()), target)) {
        throw StateError(
          'Refuse recursive cleanup outside the owned TEMP fixture',
        );
      }
      await root.delete(recursive: true);
    }
  });

  test('acquisition preserves the first native-lock ACK error and releases after a second close ACK error', () async {
    final io = _Io(root, _Fault.acquisitionAck);
    final failure = await IOOverrides.runWithIOOverrides(() async {
      try {
        final acquired = await lockLibraryActivation(root);
        await acquired.close();
        return null;
      } catch (error) {
        return error;
      }
    }, io);
    expect(io.nativeLockSucceeded, true);
    expect(io.nativeCloseSucceeded, true);
    expect(io.closeAttempts, greaterThanOrEqualTo(1));
    expect(failure, same(io.firstLockError));
    expect(failure, isNot(same(io.secondCloseError)));
    // Outside the faulting IO zone, both the OS handle and process tail are free.
    final next = await lockLibraryActivation(root)
        .timeout(const Duration(seconds: 5));
    try {
      await next.unlock();
    } finally {
      await next.close();
    }
    expect((await activeLibrary(root)).path, root.path);
  });

  test('a rejected pre-effect rename preserves its original error when intact pending proof is readable', () async {
    final io = _Io(root, _Fault.beforeRename);
    final failure = await IOOverrides.runWithIOOverrides(
      () => _capture(fixture.backup.activate(fixture.preview)),
      io,
    );
    expect(io.nativePendingWriteSucceeded, true);
    expect(io.renameRejectedBeforeEffect, true);
    expect(io.nativeRenameAttempted, false);
    expect(io.pendingProofReadSucceeded, true);
    expect(failure, same(io.renameError));
    expect(await File(io.attemptedDestination!).exists(), false);
    expect((await activeLibrary(root)).path, root.path);
    expect(await fixture.backup.discardPrepared(fixture.preview), true);
    expect(await Directory(fixture.preview.directory).exists(), false);
  });

  test('unreadable pending proof makes a pre-effect rename uncertain and stays sticky after reads recover', () async {
    final io = _Io(root, _Fault.beforeRenameUnreadablePending);
    final failure = await IOOverrides.runWithIOOverrides(
      () => _capture(fixture.backup.activate(fixture.preview)),
      io,
    );
    expect(io.nativePendingWriteSucceeded, true);
    expect(io.renameRejectedBeforeEffect, true);
    expect(io.nativeRenameAttempted, false);
    expect(io.pendingProofReadFailures, greaterThan(0));
    expect(failure, isA<RestoreActivationUncertain>());
    expect(await File(io.attemptedDestination!).exists(), false);
    // Real reads now work again. No current .json can explain the protection.
    expect(await File(io.pendingPath!).readAsString(), io.writtenPayload);
    expect((await activeLibrary(root)).path, root.path);
    final fresh = BackupPreview(
      '${fixture.preview.directory}${p.separator}.',
      Map<String, dynamic>.of(fixture.preview.metadata),
      fixture.preview.bytes,
      activationSeal: fixture.preview.activationSeal,
    );
    final anotherService = LibraryBackup(fixture.store, root, root);
    expect(await anotherService.discardPrepared(fresh), false);
    expect(await fixture.backup.discardPrepared(fixture.preview), false);
    expect(await Directory(fixture.preview.directory).exists(), true);
  });
}
