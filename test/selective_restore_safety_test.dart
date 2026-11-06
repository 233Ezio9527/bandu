import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/source_fingerprint.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sql;

void main() {
  late Directory fixture, localRoot, incomingRoot;
  late ReaderStore local, incoming;
  late SelectiveRestore service;
  var sequence = 0;

  setUp(() async {
    sequence = 0;
    fixture = await Directory.systemTemp.createTemp('bandu-restore-safety-');
    localRoot = await Directory(p.join(fixture.path, 'local')).create();
    incomingRoot = await Directory(p.join(fixture.path, 'incoming')).create();
    local = ReaderStore(File(p.join(localRoot.path, 'reader.sqlite')));
    incoming = ReaderStore(File(p.join(incomingRoot.path, 'reader.sqlite')));
    service = SelectiveRestore(local, localRoot, localRoot);
  });

  tearDown(() async {
    await local.close();
    await incoming.close();
    if (!p.basename(fixture.path).startsWith('bandu-restore-safety-')) {
      throw StateError('Unexpected test root');
    }
    await fixture.delete(recursive: true);
  });

  Future<String> digest(File file) async =>
      '${await sha256.bind(file.openRead()).first}';

  Future<int> seed(ReaderStore store, Directory root, String text) async {
    final file = File(p.join(root.path, 'originals', '${sequence++}.txt'));
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
    final id = await store.addBook('安全验证合成书', file.path);
    await store.addBlocks(id, [TextBlock(0, 0, text)]);
    await store.setState(id, 'ready');
    await store.saveOriginalFingerprint(
      id,
      '合成原文.txt',
      'txt',
      SourceFingerprint(
        '${sha256.convert(utf8.encode(text))}',
        utf8.encode(text).length,
      ),
    );
    return id;
  }

  Future<BackupPreview> inspect() async {
    final archive = await LibraryBackup(
      incoming,
      incomingRoot,
      incomingRoot,
    ).create(Directory(p.join(incomingRoot.path, 'export-${sequence++}')));
    return LibraryBackup(local, localRoot, localRoot).inspect(archive);
  }

  Future<RestoreReview> choose(BackupPreview preview, int incomingBook) async =>
      service.review(preview, [
        RestoreDecision(
          familyId: (await incoming.bookVersion(incomingBook)).familyId,
          action: RestoreAction.copy,
        ),
      ]);

  Future<List<String>> published() async {
    final parent = Directory(p.join(localRoot.path, 'library-activations'));
    if (!await parent.exists()) return [];
    final names = [
      await for (final entry in parent.list(followLinks: false))
        if (entry is File && p.extension(entry.path) == '.json')
          p.basename(entry.path),
    ]..sort();
    return names;
  }

  void owned(String path) {
    if (!p.isWithin(p.absolute(fixture.path), p.absolute(path))) {
      throw StateError('Test link escaped its synthetic fixture');
    }
  }

  String psQuote(String value) => "'${value.replaceAll("'", "''")}'";

  Future<void> junction(String link, String target) async {
    owned(link);
    owned(target);
    if (Platform.isWindows) {
      final result = await Process.run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "\$ErrorActionPreference='Stop'; New-Item -ItemType Junction "
            '-Path ${psQuote(link)} -Target ${psQuote(target)} | Out-Null',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    } else {
      await Link(link).create(target);
    }
  }

  Future<void> unlinkDirectory(String link) async {
    owned(link);
    if (Platform.isWindows) {
      // No recursive option: delete this exact junction, never its target.
      final result = await Process.run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "\$ErrorActionPreference='Stop'; [IO.Directory]::Delete(${psQuote(link)})",
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    } else {
      await Link(link).delete();
    }
  }

  test('linked restore directory is refused before writable migration reaches its target', () async {
    await seed(local, localRoot, '本机保持不变。');
    await seed(incoming, incomingRoot, '备份保持不变。');
    final preview = await inspect();
    final externalDb = File(p.join(preview.directory, 'reader.sqlite'));
    final before = await digest(externalDb);
    final alias = p.join(
      localRoot.path,
      'restored-libraries',
      'restore-linked-directory',
    );
    await junction(alias, preview.directory);
    try {
      final linked = BackupPreview(alias, preview.metadata, preview.bytes);
      await expectLater(service.catalog(linked), throwsFormatException);
      expect(await digest(externalDb), before);
      expect(await published(), isEmpty);
      expect((await activeLibrary(localRoot)).path, localRoot.path);
    } finally {
      await unlinkDirectory(alias);
      expect(await externalDb.exists(), true);
    }
  });

  test(
    'linked inspected database is refused without mutating the outside file',
    () async {
      await seed(local, localRoot, '本机原文。');
      await seed(incoming, incomingRoot, '备份原文。');
      final preview = await inspect();
      final database = File(p.join(preview.directory, 'reader.sqlite'));
      final outside = File(p.join(fixture.path, 'outside.sqlite'));
      await database.copy(outside.path);
      final before = await digest(outside);
      await database.delete();
      final link = Link(database.path);
      try {
        await link.create(outside.path);
      } on FileSystemException catch (error) {
        // Symlink creation can require Windows developer mode or privilege;
        // junction coverage above remains mandatory on Windows.
        await outside.copy(database.path);
        markTestSkipped(
          'Host cannot create file symlinks: ${error.osError?.errorCode}',
        );
        return;
      }
      try {
        await expectLater(service.catalog(preview), throwsFormatException);
        expect(await digest(outside), before);
        expect(await published(), isEmpty);
      } finally {
        await link.delete();
        expect(await outside.exists(), true);
      }
    },
  );

  test(
    'restored-libraries ancestor junction cannot redirect staged writes',
    () async {
      await seed(local, localRoot, '本机原文。');
      await seed(incoming, incomingRoot, '备份原文。');
      final preview = await inspect();
      final libraryParent = Directory(
        p.join(localRoot.path, 'restored-libraries'),
      );
      final outside = Directory(
        p.join(fixture.path, 'outside-restored-libraries'),
      );
      await libraryParent.rename(outside.path);
      await junction(libraryParent.path, outside.path);
      final database = File(
        p.join(outside.path, p.basename(preview.directory), 'reader.sqlite'),
      );
      final before = await digest(database);
      try {
        await expectLater(service.catalog(preview), throwsFormatException);
        expect(await digest(database), before);
        expect(await published(), isEmpty);
      } finally {
        await unlinkDirectory(libraryParent.path);
        await outside.rename(libraryParent.path);
      }
    },
  );

  test('an intervening full-library activation invalidates a prepared selective result', () async {
    final localId = await seed(local, localRoot, '本机原文。');
    final incomingId = await seed(incoming, incomingRoot, '备份原文。');
    final preview = await inspect(), review = await choose(preview, incomingId);
    final merged = await service.prepare(preview, review);
    final full = await inspect();
    await LibraryBackup(local, localRoot, localRoot).activate(full);
    final markers = await published();
    expect(markers, hasLength(1));
    await expectLater(service.activate(merged, review), throwsFormatException);
    expect(await published(), markers);
    expect((await activeLibrary(localRoot)).path, full.directory);
    expect((await local.selection(localId, 0, 5)).text, '本机原文。');
  });

  test('adding executable SQL to prepared result invalidates activation even without row changes', () async {
    await seed(local, localRoot, '本机原文。');
    final incomingId = await seed(incoming, incomingRoot, '备份原文。');
    final preview = await inspect(), review = await choose(preview, incomingId);
    final merged = await service.prepare(preview, review);
    final db = sql.sqlite3.open(p.join(merged.directory, 'reader.sqlite'));
    try {
      db.execute('''CREATE TRIGGER injected_idea_writer AFTER INSERT ON ideas
        BEGIN UPDATE ideas SET body='injected' WHERE id=NEW.id; END''');
    } finally {
      db.close();
    }
    await expectLater(service.activate(merged, review), throwsFormatException);
    expect(await published(), isEmpty);
    expect((await activeLibrary(localRoot)).path, localRoot.path);
  });

  test(
    'prepared original bytes are sealed independently of database metadata',
    () async {
      await seed(local, localRoot, '本机原文。');
      final incomingId = await seed(incoming, incomingRoot, '备份原文。');
      final preview = await inspect(),
          review = await choose(preview, incomingId);
      final merged = await service.prepare(preview, review);
      final original = File(p.join(merged.directory, 'originals', '1.txt'));
      expect(await original.exists(), true);
      await original.writeAsString('相同长度。');
      await expectLater(
        service.activate(merged, review),
        throwsFormatException,
      );
      expect(await published(), isEmpty);
      expect((await activeLibrary(localRoot)).path, localRoot.path);
    },
  );

  test(
    'cancellation preserves source database, original and activation state',
    () async {
      final localId = await seed(local, localRoot, '本机原文。');
      final incomingId = await seed(incoming, incomingRoot, '备份原文。');
      final preview = await inspect(),
          review = await choose(preview, incomingId);
      final before = await digest(
        File(p.join(localRoot.path, 'originals', '0.txt')),
      );
      await expectLater(
        service.prepare(preview, review, cancelled: () => true),
        throwsFormatException,
      );
      expect(
        await digest(File(p.join(localRoot.path, 'originals', '0.txt'))),
        before,
      );
      expect((await local.selection(localId, 0, 5)).text, '本机原文。');
      expect(await published(), isEmpty);
      expect((await activeLibrary(localRoot)).path, localRoot.path);
    },
  );

  test('local original changed after prepare invalidates activation without database writes', () async {
    final localId = await seed(local, localRoot, '本机原文。');
    final incomingId = await seed(incoming, incomingRoot, '备份原文。');
    final preview = await inspect(), review = await choose(preview, incomingId);
    final merged = await service.prepare(preview, review);
    final original = File(p.join(localRoot.path, 'originals', '0.txt'));
    await original.writeAsString('改过原文。');
    await expectLater(service.activate(merged, review), throwsFormatException);
    expect(await published(), isEmpty);
    expect((await activeLibrary(localRoot)).path, localRoot.path);
    expect(await original.readAsString(), '改过原文。');
    expect((await local.selection(localId, 0, 5)).text, '本机原文。');
  });

  test('reinspecting one raw archive keeps stable provenance despite new restore paths', () async {
    await seed(local, localRoot, '本机原文。');
    await seed(incoming, incomingRoot, '备份原文。');
    final archive = await LibraryBackup(
      incoming,
      incomingRoot,
      incomingRoot,
    ).create(Directory(p.join(incomingRoot.path, 'one-raw-archive')));
    final expected = await digest(archive);
    final backup = LibraryBackup(local, localRoot, localRoot);
    final first = await backup.inspect(archive),
        second = await backup.inspect(archive);
    expect(first.directory, isNot(second.directory));
    expect(first.metadata['archiveSha256'], expected);
    expect(second.metadata['archiveSha256'], expected);
    final one = sql.sqlite3.open(p.join(first.directory, 'reader.sqlite'));
    final two = sql.sqlite3.open(p.join(second.directory, 'reader.sqlite'));
    try {
      expect(
        one.select('SELECT path FROM books').single['path'],
        isNot(two.select('SELECT path FROM books').single['path']),
      );
    } finally {
      one.close();
      two.close();
    }
    expect(await published(), isEmpty);
  });

  test(
    'activated selective result remains an ordinary complete-backup round trip',
    () async {
      final localId = await seed(local, localRoot, '本机原文。');
      final incomingId = await seed(incoming, incomingRoot, '备份原文。');
      await IdeaRepository(local).add(localId, '本机点子', []);
      await IdeaRepository(incoming).add(incomingId, '备份点子', []);
      final preview = await inspect(),
          review = await choose(preview, incomingId);
      final merged = await service.prepare(preview, review);
      await service.activate(merged, review);
      final active = await activeLibrary(localRoot);
      final opened = ReaderStore(File(p.join(active.path, 'reader.sqlite')));
      try {
        final archive = await LibraryBackup(opened, active, localRoot).create(
          Directory(p.join(active.path, '.maintenance', 'full-roundtrip')),
        );
        final checked = await LibraryBackup(
          opened,
          active,
          localRoot,
        ).inspect(archive);
        expect(checked.logicalBooks, 2);
        expect(checked.sourceVersions, 2);
        expect(checked.ideas, 2);
        expect(checked.includesCredentials, false);
        final db = sql.sqlite3.open(p.join(checked.directory, 'reader.sqlite'));
        try {
          expect(db.select('PRAGMA foreign_key_check'), isEmpty);
          expect(
            db
                .select('SELECT body FROM ideas ORDER BY id')
                .map((r) => r['body']),
            ['本机点子', '备份点子'],
          );
          final paths = db.select('SELECT path FROM books ORDER BY id');
          expect(
            await File(paths.first['path'] as String).readAsString(),
            '本机原文。',
          );
          expect(
            await File(paths.last['path'] as String).readAsString(),
            '备份原文。',
          );
        } finally {
          db.close();
        }
        expect((await activeLibrary(localRoot)).path, active.path);
      } finally {
        await opened.close();
      }
    },
  );
}
