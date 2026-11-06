import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Non-page activation regressions using actual file I/O and SQLite.
enum _Fault { unlockAcknowledgement, renameAcknowledgement, pendingWriteGate }

final class _ActivationIo extends IOOverrides {
  _ActivationIo(this.container, this.libraryName, this.fault);
  final Directory container;
  final String libraryName;
  final _Fault fault;
  final writeEntered = Completer<void>();
  final writeRelease = Completer<void>();
  bool actualUnlockCompleted = false;
  bool actualRenameCompleted = false;
  bool actualPendingFlushCompleted = false;
  bool matchingPublishedMarkerSeenBeforeFault = false;
  int faultCount = 0;

  String get lockPath => p.join(container.path, 'library-activation.lock');
  String get markersPath => p.join(container.path, 'library-activations');

  @override
  File createFile(String path) {
    final native = super.createFile(path);
    final absolute = p.normalize(p.absolute(path));
    final lock = p.equals(absolute, p.normalize(p.absolute(lockPath)));
    final pending =
        p.equals(p.dirname(absolute), p.normalize(p.absolute(markersPath))) &&
        RegExp(r'^[0-9]{1,19}\.pending$').hasMatch(p.basename(absolute));
    return lock || pending
        ? _ActivationFile(native, this, isLock: lock, isPending: pending)
        : native;
  }

  Future<void> observePublishedMarker() async {
    final directory = Directory(markersPath);
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      final decoded = jsonDecode(await entity.readAsString());
      if (decoded is Map && decoded['library'] == libraryName) {
        matchingPublishedMarkerSeenBeforeFault = true;
      }
    }
  }

  void releaseWrite() {
    if (!writeRelease.isCompleted) writeRelease.complete();
  }
}

final class _ActivationFile implements File {
  _ActivationFile(
    this.native,
    this.owner, {
    required this.isLock,
    required this.isPending,
  });
  final File native;
  final _ActivationIo owner;
  final bool isLock, isPending;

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
    final opened = await native.open(mode: mode);
    return isLock ? _ActivationRandomAccessFile(opened, owner) : opened;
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
    if (isPending && owner.fault == _Fault.pendingWriteGate) {
      // Actual native write+flush+close already completed. Delay only its ACK.
      owner.actualPendingFlushCompleted = flush;
      if (!owner.writeEntered.isCompleted) owner.writeEntered.complete();
      await owner.writeRelease.future;
    }
    return result;
  }

  @override
  Future<File> rename(String newPath) async {
    final result = await native.rename(newPath);
    if (isPending &&
        owner.fault == _Fault.renameAcknowledgement &&
        p.extension(newPath) == '.json') {
      owner.actualRenameCompleted = true;
      await owner.observePublishedMarker();
      owner.faultCount++;
      throw FileSystemException(
        'Synthetic lost acknowledgement after actual activation rename',
        newPath,
      );
    }
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected delegated File API: ${invocation.memberName}',
  );
}

final class _ActivationRandomAccessFile implements RandomAccessFile {
  _ActivationRandomAccessFile(this.native, this.owner);
  final RandomAccessFile native;
  final _ActivationIo owner;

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
    await native.unlock(start, end);
    owner.actualUnlockCompleted = true;
    if (owner.fault == _Fault.unlockAcknowledgement && owner.faultCount == 0) {
      await owner.observePublishedMarker();
      owner.faultCount++;
      throw FileSystemException(
        'Synthetic lost acknowledgement after actual activation unlock',
        owner.lockPath,
      );
    }
    return this;
  }

  @override
  Future<void> close() => native.close();
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected delegated RandomAccessFile API: ${invocation.memberName}',
  );
}

final class _Fixture {
  _Fixture(this.directory);
  final Directory directory;
  late final Directory container = Directory(p.join(directory.path, 'local'));
  late final File original = File(
    p.join(container.path, 'originals', 'synthetic.txt'),
  );
  late final ReaderStore store;
  late final LibraryBackup backup;
  late final BackupPreview preview;
  late final String beforeOldDataSignature;
  late final String beforeOriginalSha;

  Future<void> prepare() async {
    await original.parent.create(recursive: true);
    const body = 'Synthetic original and personal records must survive.';
    await original.writeAsString(body, flush: true);
    store = ReaderStore(File(p.join(container.path, 'reader.sqlite')));
    try {
      final book = await store.addBook('Synthetic original', original.path);
      await store.addBlocks(book, [const TextBlock(0, 0, body)]);
      await store.setState(book, 'ready');
      await store.customStatement(
        'INSERT INTO idea_drafts(name,body) VALUES(?,?)',
        ['new:$book:0', 'Synthetic old personal draft'],
      );
      backup = LibraryBackup(store, container, container);
      final archive = await backup.create(
        Directory(p.join(directory.path, 'backup-work')),
      );
      preview = await backup.inspect(archive);
      beforeOldDataSignature = await oldDataSignature();
      beforeOriginalSha = '${await sha256.bind(original.openRead()).first}';
    } catch (_) {
      await store.close();
      rethrow;
    }
  }

  Future<String> oldDataSignature() async {
    final books = await store
        .customSelect('SELECT * FROM books ORDER BY id')
        .get();
    final drafts = await store
        .customSelect('SELECT name,body FROM idea_drafts ORDER BY name')
        .get();
    return '${sha256.convert(utf8.encode(jsonEncode([
      [for (final row in books) row.data],
      [for (final row in drafts) row.data],
    ])))}';
  }

  Future<Map<String, Object?>> observed() async {
    final markers = Directory(p.join(container.path, 'library-activations'));
    final published = <Map<String, Object?>>[];
    if (await markers.exists()) {
      await for (final entity in markers.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.json')) {
          published.add({
            'name': p.basename(entity.path),
            'value': jsonDecode(await entity.readAsString()),
          });
        }
      }
    }
    Map<String, Object?> resolved;
    try {
      final active = await activeLibrary(container);
      resolved = {
        'resolvesToExistingLibrary': await File(
          p.join(active.path, 'reader.sqlite'),
        ).exists(),
        'path': active.path,
      };
    } catch (error) {
      resolved = {
        'resolvesToExistingLibrary': false,
        'errorType': '${error.runtimeType}',
        'error': '$error',
      };
    }
    return {
      'publishedMarkers': published,
      'preparedDirectoryExists': await Directory(preview.directory).exists(),
      'preparedDirectory': preview.directory,
      'oldDatabaseExists': await File(p.join(container.path, 'reader.sqlite'))
          .exists(),
      'oldDataSignatureUnchanged':
          await oldDataSignature() == beforeOldDataSignature,
      'oldOriginalShaUnchanged':
          '${await sha256.bind(original.openRead()).first}' ==
          beforeOriginalSha,
      'active': resolved,
    };
  }

  Future<void> saveObservation(Map<String, Object?> value) async {
    final output = File(p.join(directory.path, 'observed.json'));
    if (await output.exists()) {
      throw StateError('Never replace observed evidence');
    }
    await output.create(exclusive: true);
    await output.writeAsString(jsonEncode(value), flush: true);
  }
}

Future<({bool activated, Object? failure})> _equivalentCurrentCaller(
  _Fixture fixture,
) async {
  // Use the production activation/discard policy without opening a page.
  // No replacement activation implementation or fabricated success result.
  var activated = false;
  Object? failure;
  try {
    await fixture.backup.activate(fixture.preview);
    activated = true;
  } catch (error) {
    failure = error;
  } finally {
    fixture.preview.discardCredentials();
    if (!activated) {
      await fixture.backup.discardPrepared(fixture.preview);
    }
  }
  return (activated: activated, failure: failure);
}

void main() {
  late Directory output;
  setUpAll(() async {
    output = await Directory.systemTemp.createTemp(
      'bandu-activation-publication-',
    );
  });
  tearDownAll(() async {
    if (!p.basename(output.path).startsWith('bandu-activation-publication-') ||
        !p.equals(
          output.absolute.parent.path,
          Directory.systemTemp.absolute.path,
        ) ||
        !p.equals(
          p.normalize(output.resolveSymbolicLinksSync()),
          p.normalize(output.absolute.path),
        )) {
      throw StateError('Refuse cleanup outside the owned temporary fixture');
    }
    await output.delete(recursive: true);
  });

  for (final fault in [
    _Fault.unlockAcknowledgement,
    _Fault.renameAcknowledgement,
  ]) {
    test('published activation remains readable after ${fault.name}', () async {
      final fixture = _Fixture(Directory(p.join(output.path, fault.name)));
      await fixture.prepare();
      final io = _ActivationIo(
        fixture.container,
        p.basename(fixture.preview.directory),
        fault,
      );
      try {
        final result = await IOOverrides.runWithIOOverrides(
          () => _equivalentCurrentCaller(fixture),
          io,
        ).timeout(const Duration(seconds: 15));
        final actual = await fixture.observed();
        await fixture.saveObservation({
          'case': fault.name,
          'actualNativeUnlockCompleted': io.actualUnlockCompleted,
          'actualNativeRenameCompleted': io.actualRenameCompleted,
          'matchingPublishedMarkerSeenBeforeFault':
              io.matchingPublishedMarkerSeenBeforeFault,
          'injectedFaultCount': io.faultCount,
          'callerActivated': result.activated,
          'activationFailureType': '${result.failure.runtimeType}',
          'activationFailure': '${result.failure}',
          'actual': actual,
          'nonUiOnly': true,
        });
        expect(result.activated, true);
        expect(result.failure, isNull);
        expect(io.faultCount, 1);
        expect(io.matchingPublishedMarkerSeenBeforeFault, true);
        expect(actual['oldDataSignatureUnchanged'], true);
        expect(actual['oldOriginalShaUnchanged'], true);
        expect(
          (actual['active'] as Map)['resolvesToExistingLibrary'],
          true,
          reason: 'A published library must not be deleted by failed caller cleanup',
        );
      } finally {
        io.releaseWrite();
        fixture.preview.discardCredentials();
        await fixture.store.close();
        // The shared temporary fixture is removed only after all cases finish.
      }
    });
  }

  test('cancellation during pending marker write cannot publish', () async {
    final fixture = _Fixture(
      Directory(p.join(output.path, 'pendingWriteCancel')),
    );
    await fixture.prepare();
    final io = _ActivationIo(
      fixture.container,
      p.basename(fixture.preview.directory),
      _Fault.pendingWriteGate,
    );
    var cancelled = false, cancelledChecks = 0, checksAtCancellation = 0;
    final operation = IOOverrides.runWithIOOverrides(() async {
      try {
        await fixture.backup.activate(
          fixture.preview,
          cancelled: () {
            cancelledChecks++;
            return cancelled;
          },
        );
        return (success: true, error: null as Object?);
      } catch (error) {
        return (success: false, error: error as Object?);
      }
    }, io);
    try {
      await io.writeEntered.future.timeout(const Duration(seconds: 5));
      expect(io.actualPendingFlushCompleted, true);
      final beforeCancel = await fixture.observed();
      expect(beforeCancel['publishedMarkers'], isEmpty);
      checksAtCancellation = cancelledChecks;
      cancelled = true;
      io.releaseWrite();
      final result = await operation.timeout(const Duration(seconds: 15));
      final actual = await fixture.observed();
      await fixture.saveObservation({
        'case': 'pendingWriteCancel',
        'actualNativePendingWriteFlushCompleted':
            io.actualPendingFlushCompleted,
        'cancelledWhileWriteAwaitHeld': cancelled,
        'checksAtCancellation': checksAtCancellation,
        'checksAfterCancellation': cancelledChecks - checksAtCancellation,
        'activationSucceeded': result.success,
        'activationFailureType': '${result.error.runtimeType}',
        'actual': actual,
        'nonUiOnly': true,
      });
      expect(actual['oldDataSignatureUnchanged'], true);
      expect(actual['oldOriginalShaUnchanged'], true);
      expect(result.error, isA<FormatException>());
      expect(actual['publishedMarkers'], isEmpty);
      expect((actual['active'] as Map)['path'], fixture.container.path);
    } finally {
      io.releaseWrite();
      try {
        await operation.timeout(const Duration(seconds: 15));
      } finally {
        fixture.preview.discardCredentials();
        await fixture.store.close();
      }
    }
  });
}
