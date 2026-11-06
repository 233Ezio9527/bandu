import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_paths.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Isolated TEMP fixtures for the prepared-library discard policy.
// No widget/page/native-App calls, production hooks, or fabricated activation.
const _prefix = 'bandu-activation-safe-discard-';

final class _CommitAckStore extends ReaderStore {
  _CommitAckStore(super.file);
  bool failNextTransactionAck = false;
  bool actualNoRowStatementCompleted = false;
  bool actualTransactionCompletedBeforeFault = false;

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (statement == 'UPDATE books SET title=title WHERE 0') {
      actualNoRowStatementCompleted = true;
    }
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    final fault = failNextTransactionAck;
    if (fault) failNextTransactionAck = false;
    final value = await super.transaction(action, requireNew: requireNew);
    if (fault) {
      // The real Drift/SQLite outer transaction has actually completed.
      actualTransactionCompletedBeforeFault = true;
      throw StateError(
        'Synthetic lost acknowledgement after actual outer COMMIT',
      );
    }
    return value;
  }
}

final class _Fixture {
  _Fixture(this.root);
  final Directory root;
  _CommitAckStore? _store;
  _CommitAckStore get store => _store!;
  late final LibraryBackup backup;
  late final File archive;
  late final BackupPreview preview;

  Future<void> prepare() async {
    final original = File(p.join(root.path, 'originals', 'synthetic.txt'));
    await original.parent.create();
    const body = 'Synthetic source, not a real user library.';
    await original.writeAsString(body, flush: true);
    _store = _CommitAckStore(File(p.join(root.path, 'reader.sqlite')));
    final book = await store.addBook('Synthetic book', original.path);
    await store.addBlocks(book, [const TextBlock(0, 0, body)]);
    await store.setState(book, 'ready');
    backup = LibraryBackup(store, root, root);
    archive = await backup.create(Directory(p.join(root.path, 'backup-work')));
    preview = await backup.inspect(archive);
  }

  BackupPreview freshObjectFor(BackupPreview old) => BackupPreview(
    old.directory,
    Map<String, dynamic>.of(old.metadata),
    old.bytes,
    activationSeal: old.activationSeal,
  );

  Future<void> close() async {
    await _store?.close();
  }
}

final class _Io extends IOOverrides {
  _Io(this.root);
  final Directory root;
  String? unreadableMarker;
  bool holdPendingWrite = false;
  bool failAfterUnlock = false, failAfterClose = false;
  final entered = Completer<void>(), release = Completer<void>();
  final lockOpenGateStates = <bool>[];
  int markerReadFaults = 0, unlockAttempts = 0, closeAttempts = 0;
  bool nativePendingFlushCompleted = false;
  bool nativeUnlockCompleted = false, nativeCloseCompleted = false;
  String get markers => p.join(root.path, 'library-activations');
  String get lock => p.join(root.path, 'library-activation.lock');

  bool same(String a, String b) =>
      p.equals(p.normalize(p.absolute(a)), p.normalize(p.absolute(b)));

  bool pending(String value) =>
      same(p.dirname(value), markers) &&
      RegExp(r'^[0-9]{1,19}\.pending$').hasMatch(p.basename(value));

  @override
  File createFile(String path) {
    final native = super.createFile(path);
    return same(path, lock) ||
            pending(path) ||
            unreadableMarker != null && same(path, unreadableMarker!)
        ? _File(native, this)
        : native;
  }

  @override
  Directory createDirectory(String path) {
    final native = super.createDirectory(path);
    return unreadableMarker != null && same(path, markers)
        ? _MarkerDirectory(native, this)
        : native;
  }

  void releaseWrite() {
    if (!release.isCompleted) release.complete();
  }

  Never failRead() {
    markerReadFaults++;
    throw FileSystemException(
      'Synthetic unreadable activation marker',
      unreadableMarker!,
    );
  }
}

final class _MarkerDirectory implements Directory {
  _MarkerDirectory(this.native, this.io);
  final Directory native;
  final _Io io;
  @override
  String get path => native.path;
  @override
  String resolveSymbolicLinksSync() => native.resolveSymbolicLinksSync();
  @override
  Future<bool> exists() => native.exists();
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    await for (final entity in native.list(
      recursive: recursive,
      followLinks: followLinks,
    )) {
      // Directory.list yields native File objects without File() construction.
      yield entity is File && io.same(entity.path, io.unreadableMarker!)
          ? _File(entity, io)
          : entity;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected Directory API: ${invocation.memberName}');
}

final class _File implements File {
  _File(this.native, this.io);
  final File native;
  final _Io io;
  bool get unreadable =>
      io.unreadableMarker != null && io.same(path, io.unreadableMarker!);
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
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      unreadable ? io.failRead() : native.readAsString(encoding: encoding);
  @override
  Future<Uint8List> readAsBytes() async =>
      unreadable ? io.failRead() : native.readAsBytes();
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      unreadable ? io.failRead() : native.openRead(start, end);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    if (unreadable) io.failRead();
    if (io.same(path, io.lock)) {
      io.lockOpenGateStates.add(io.release.isCompleted);
    }
    final opened = await native.open(mode: mode);
    return io.same(path, io.lock) ? _RandomFile(opened, io) : opened;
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
    if (io.holdPendingWrite && io.pending(path)) {
      io.nativePendingFlushCompleted = flush;
      if (!io.entered.isCompleted) io.entered.complete();
      await io.release.future;
    }
    return result;
  }

  @override
  Future<File> rename(String newPath) => native.rename(newPath);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected File API: ${invocation.memberName}');
}

final class _RandomFile implements RandomAccessFile {
  _RandomFile(this.native, this.io);
  final RandomAccessFile native;
  final _Io io;
  @override
  Future<RandomAccessFile> lock([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) async {
    await native.lock(mode, start, end);
    return this;
  }

  @override
  Future<RandomAccessFile> unlock([int start = 0, int end = -1]) async {
    io.unlockAttempts++;
    await native.unlock(start, end);
    io.nativeUnlockCompleted = true;
    if (io.failAfterUnlock) {
      throw FileSystemException('Synthetic post-unlock failure', io.lock);
    }
    return this;
  }

  @override
  Future<void> close() async {
    io.closeAttempts++;
    await native.close();
    io.nativeCloseCompleted = true;
    if (io.failAfterClose) {
      throw FileSystemException('Synthetic post-close failure', io.lock);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected RandomAccessFile API: ${invocation.memberName}',
  );
}

Future<Object?> _captureError(Future<void> operation) async {
  try {
    await operation;
    return null;
  } catch (error) {
    return error;
  }
}

Future<({bool? deleted, Object? error})> _captureDiscard(
  Future<bool> operation,
) async {
  try {
    return (deleted: await operation, error: null);
  } catch (error) {
    return (deleted: null, error: error);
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

  test(
    'unpublished prepared libraries may be discarded through both data APIs',
    () async {
      expect(await fixture.backup.discardPrepared(fixture.preview), true);
      expect(await Directory(fixture.preview.directory).exists(), false);
      final next = await fixture.backup.inspect(fixture.archive);
      final selective = SelectiveRestore(fixture.store, root, root);
      expect(await selective.discardPrepared(next), true);
      expect(await Directory(next.directory).exists(), false);
      expect((await activeLibrary(root)).path, root.path);
    },
  );

  test('the currently running root is never a discard target', () async {
    final forged = BackupPreview(
      root.path,
      Map.of(fixture.preview.metadata),
      fixture.preview.bytes,
    );
    expect(await fixture.backup.discardPrepared(forged), false);
    expect(await File(p.join(root.path, 'reader.sqlite')).exists(), true);
    expect(
      (await fixture.store
              .customSelect('SELECT count(*) n FROM books')
              .getSingle())
          .read<int>('n'),
      1,
    );
    expect((await activeLibrary(root)).path, root.path);
  });

  test('current and historical publications remain protected for fresh Preview objects', () async {
    final first = fixture.preview;
    await fixture.backup.activate(first);
    final second = await fixture.backup.inspect(fixture.archive);
    await fixture.backup.activate(second);
    for (final candidate in [
      first,
      fixture.freshObjectFor(first),
      second,
      fixture.freshObjectFor(second),
    ]) {
      expect(await fixture.backup.discardPrepared(candidate), false);
      expect(await Directory(candidate.directory).exists(), true);
    }
    expect((await activeLibrary(root)).path, second.directory);
  });

  test('malformed publication metadata fails closed without deleting an unrelated prepared library', () async {
    final markers = Directory(p.join(root.path, 'library-activations'));
    await markers.create();
    await File(p.join(markers.path, '1000000.json'))
        .writeAsString('{', flush: true);
    expect(await fixture.backup.discardPrepared(fixture.preview), false);
    expect(await Directory(fixture.preview.directory).exists(), true);
  });

  test('an unreadable publication marker fails closed even when it references another library', () async {
    final other = await fixture.backup.inspect(fixture.archive);
    final markers = Directory(p.join(root.path, 'library-activations'));
    await markers.create();
    final marker = File(p.join(markers.path, '1000000.json'));
    await marker.writeAsString(
      jsonEncode({'library': p.basename(other.directory)}),
      flush: true,
    );
    final io = _Io(root)..unreadableMarker = marker.path;
    final discarded = await IOOverrides.runWithIOOverrides(
      () => fixture.backup.discardPrepared(fixture.preview),
      io,
    );
    expect(io.markerReadFaults, greaterThan(0));
    expect(discarded, false);
    expect(await Directory(fixture.preview.directory).exists(), true);
    expect(await Directory(other.directory).exists(), true);
  });

  test('discard waits behind activation publication and preserves the new active library', () async {
    final io = _Io(root)..holdPendingWrite = true;
    await IOOverrides.runWithIOOverrides(() async {
      final activating = _captureError(
        fixture.backup.activate(fixture.preview),
      );
      Future<({bool? deleted, Object? error})>? discarding;
      var discardCompleted = false;
      try {
        await io.entered.future.timeout(const Duration(seconds: 5));
        expect(io.nativePendingFlushCompleted, true);
        final queuedDiscard = _captureDiscard(
          fixture.backup.discardPrepared(fixture.preview),
        );
        discarding = queuedDiscard;
        unawaited(
          queuedDiscard.then((_) {
            discardCompleted = true;
          }),
        );
        await Future<void>.delayed(Duration.zero);
        expect(discardCompleted, false);
        expect(await Directory(fixture.preview.directory).exists(), true);
        io.releaseWrite();
        expect(await activating.timeout(const Duration(seconds: 15)), isNull);
        final result = await queuedDiscard.timeout(const Duration(seconds: 15));
        expect(result.error, isNull);
        expect(result.deleted, false);
        expect(io.lockOpenGateStates.length, greaterThanOrEqualTo(2));
        expect(io.lockOpenGateStates.first, false);
        expect(
          io.lockOpenGateStates.skip(1).every((released) => released),
          true,
        );
        expect((await activeLibrary(root)).path, fixture.preview.directory);
        expect(await Directory(fixture.preview.directory).exists(), true);
      } finally {
        io.releaseWrite();
        try {
          await activating.timeout(const Duration(seconds: 15));
        } finally {
          if (discarding != null) {
            await discarding.timeout(const Duration(seconds: 15));
          }
        }
      }
    }, io);
  });

  test('a real old-library writer COMMIT followed by lost ACK does not undo selective publication', () async {
    final service = SelectiveRestore(fixture.store, root, root);
    final catalog = await service.catalog(fixture.preview);
    final review = await service.review(fixture.preview, [
      RestoreDecision(
        familyId: catalog.incoming.single.id,
        action: RestoreAction.copy,
      ),
    ]);
    final merged = await service.prepare(fixture.preview, review);
    fixture.store.failNextTransactionAck = true;
    final failure = await _captureError(service.activate(merged, review));
    expect(fixture.store.actualNoRowStatementCompleted, true);
    expect(fixture.store.actualTransactionCompletedBeforeFault, true);
    expect(failure, isNull);
    expect((await activeLibrary(root)).path, merged.directory);
    expect(
      await service.discardPrepared(fixture.freshObjectFor(merged)),
      false,
    );
    expect(await Directory(merged.directory).exists(), true);
  });

  test('discard attempts close after unlock failure and releases the process lock tail', () async {
    final io = _Io(root)
      ..failAfterUnlock = true
      ..failAfterClose = true;
    final outcome = await IOOverrides.runWithIOOverrides(
      () => _captureDiscard(fixture.backup.discardPrepared(fixture.preview)),
      io,
    );
    expect(outcome.error, isNull);
    expect(io.unlockAttempts, 1);
    expect(io.closeAttempts, 1);
    expect(io.nativeUnlockCompleted, true);
    expect(io.nativeCloseCompleted, true);
    // No promise that a post-delete cleanup fault recreates a deleted directory.
    final next = await lockLibraryActivation(root)
        .timeout(const Duration(seconds: 5));
    try {
      await next.unlock();
    } finally {
      await next.close();
    }
    expect(await File(p.join(root.path, 'reader.sqlite')).exists(), true);
  });
}
