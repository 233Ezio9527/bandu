import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'reader_store.dart';
import 'schema_version.dart';
import 'shelf_metadata_validation.dart';
import 'template_validation.dart';
import 'content_removal_schema.dart';
import 'content_removal_validation.dart';
import 'backup_credentials.dart';
import 'library_file_lease.dart';
import 'restore_paths.dart';
import 'restore_seal.dart';
import 'restore_usage.dart';
import 'reply_draft_normalization.dart';
import '../ai/key_vault.dart';
import '../core/local_font.dart';
import '../core/draft_write_queue.dart';
import '../core/source_fingerprint.dart';
import '../ideas/backup_validation.dart';

const _magic = 'BANDU01\n';
const _maxBooks = 100000;
const _maxEntries = 200001;
final _original = RegExp(r'^originals/[1-9][0-9]*\.(txt|md|epub|pdf|zip|cbz)$');
final _cover = RegExp(r'^covers/[1-9][0-9]*-[0-9]+\.png$');

class BackupPreview {
  const BackupPreview(
    this.directory,
    this.metadata,
    this.bytes, {
    this.credentials,
    this.activationSeal,
  });
  final RestoredBackupCredentials? credentials;
  final String? activationSeal;
  int get credentialsCount => credentials?.count ?? 0;
  bool get includesCredentials => metadata['secrets'] == true;
  void discardCredentials() => credentials?.discard();
  final String directory;
  final Map<String, dynamic> metadata;
  final int bytes;
  int get books => metadata['books'] as int;
  int get sourceVersions => books;
  int get logicalBooks => metadata['logicalBooks'] as int? ?? books;
  int get ideas => metadata['ideas'] as int;
}

/// Publication may have succeeded even though its acknowledgement was lost.
/// Callers must keep the prepared library and reopen before further editing.
class RestoreActivationUncertain implements Exception {
  const RestoreActivationUncertain(this.cause);
  final Object cause;

  @override
  String toString() => '恢复状态暂时无法确认，请完全退出并重新打开后核对书库';
}

final _uncertainActivationDirectories = <String>{};
String _activationDirectoryKey(String directory) {
  final path = p.normalize(p.absolute(directory));
  return Platform.isWindows ? path.toLowerCase() : path;
}

enum _MarkerPublication { published, unpublished, uncertain }

Future<_MarkerPublication> _markerPublication(
  File destination,
  File temporary,
  String payload,
) async {
  try {
    verifyRestorePath(destination.path);
    final type = await FileSystemEntity.type(
      destination.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.file) {
      if (await destination.length() <= 1024 &&
          await destination.readAsString() == payload) {
        return _MarkerPublication.published;
      }
      return _MarkerPublication.uncertain;
    }
    if (type == FileSystemEntityType.notFound) {
      verifyRestorePath(temporary.path);
      if (await temporary.exists() &&
          await temporary.length() <= 1024 &&
          await temporary.readAsString() == payload) {
        return _MarkerPublication.unpublished;
      }
    }
  } catch (_) {
    // An unreadable or conflicting marker is not proof that nothing published.
  }
  return _MarkerPublication.uncertain;
}

/// The current library is never overwritten. A validated restore becomes the
/// next launch's library through an append-only activation marker.
bool _restoreFolder(String name) =>
    RegExp(r'^restore-[A-Za-z0-9_-]{1,64}$').hasMatch(name);
int? _activationId(String name) {
  final match = RegExp(r'^([0-9]{1,19})[.](json|pending)$').firstMatch(name);
  final id = match == null ? null : int.tryParse(match.group(1)!);
  return id != null && id > 0 ? id : null;
}

Future<File> _reserveActivationMarker(Directory directory) async {
  verifyRestorePath(directory.path);
  var id = DateTime.now().microsecondsSinceEpoch;
  await for (final entry in directory.list(followLinks: false)) {
    verifyRestorePath(entry.path);
    if (entry is! File) continue;
    final previous = _activationId(p.basename(entry.path));
    if (previous != null && previous >= id) {
      if (previous >= 0x7ffffffffffffffe) {
        throw const FormatException('恢复标记编号超出支持范围');
      }
      id = previous + 1;
    }
  }
  for (var attempt = 0; attempt < 32; attempt++) {
    final file = File(p.join(directory.path, '$id.pending'));
    verifyRestorePath(file.path);
    try {
      await file.create(exclusive: true);
      // Another instance may have published this ID after our directory scan.
      if (await File(p.setExtension(file.path, '.json')).exists()) {
        await file.delete();
        id++;
        continue;
      }
      return file;
    } on FileSystemException {
      if (!await file.exists()) rethrow;
      id++;
    }
  }
  throw const FormatException('无法预留恢复标记，请稍后重试');
}

Future<Directory> activeLibrary(Directory container) async {
  verifyRestorePath(container.path);
  final markers = Directory(p.join(container.path, 'library-activations'));
  verifyRestorePath(markers.path);
  if (!await markers.exists()) return container;
  final names = <({int id, String path})>[];
  await for (final entry in markers.list(followLinks: false)) {
    verifyRestorePath(entry.path);
    if (entry is File && p.extension(entry.path) == '.json') {
      final id = _activationId(p.basename(entry.path));
      if (id != null) names.add((id: id, path: entry.path));
    }
  }
  if (names.isEmpty) return container;
  names.sort((a, b) => a.id.compareTo(b.id));
  final marker = File(names.last.path);
  verifyRestorePath(marker.path);
  if (await marker.length() > 1024) throw const FormatException('书库标记损坏');
  final name = jsonDecode(await marker.readAsString())['library'];
  if (name is! String || !_restoreFolder(name)) {
    throw const FormatException('书库标记无效');
  }
  final root = Directory(p.join(container.path, 'restored-libraries', name));
  verifyRestorePath(root.path);
  verifyRestorePath(p.join(root.path, 'reader.sqlite'));
  verifyRestorePath(p.join(root.path, 'validated.json'));
  if (!await File(p.join(root.path, 'reader.sqlite')).exists() ||
      !await File(p.join(root.path, 'validated.json')).exists()) {
    throw const FormatException('恢复的书库不完整，原书库仍保留');
  }
  return root;
}

class LibraryBackup {
  LibraryBackup(
    this.store,
    this.root,
    this.container, {
    this.restoreVaultFactory,
  });
  final KeyVault Function(Directory)? restoreVaultFactory;
  final ReaderStore store;
  final Directory root, container;

  Future<File> create(Directory work, {BackupCredentials? credentials}) async {
    LibraryFileLease? files;
    try {
      await DraftIoQueue.drain(store);
      // Reserve before VACUUM, not after it: deletion may commit against the
      // live database while the worker still needs the snapshot's old files.
      files = await lockLibraryFiles(root);
      await work.create(recursive: true);
      final snapshot = p.join(work.path, 'snapshot.sqlite');
      await store.customStatement('VACUUM INTO ?', [snapshot]);
      return await _createInWorker(snapshot, root.path, work.path, credentials);
    } finally {
      try {
        files?.close();
      } finally {
        credentials?.discard();
      }
    }
  }

  /// Inspection never installs credentials or activates the prepared library.
  Future<BackupPreview> inspect(File source, {String? password}) =>
      _inspectInWorker(source.path, container.path, password);

  /// Delete only a provably unpublished, app-owned prepared directory. False
  /// means deletion was not confirmed; a later unlock error cannot undo a
  /// deletion already completed while holding the activation lock.
  Future<bool> discardPrepared(BackupPreview preview) async {
    LibraryActivationLock? lock;
    var discarded = false;
    try {
      lock = await lockLibraryActivation(container);
      discarded = await _discardPreparedLocked(preview);
    } catch (_) {
      // Retain data whenever ownership or publication cannot be established.
    } finally {
      if (lock != null) {
        try {
          await lock.unlock();
        } catch (_) {
          discarded = false;
        }
        try {
          await lock.close();
        } catch (_) {
          discarded = false;
        }
      }
    }
    return discarded;
  }

  Future<bool> _discardPreparedLocked(BackupPreview preview) async {
    final directory = p.normalize(p.absolute(preview.directory));
    final parent = p.normalize(
      p.absolute(p.join(container.path, 'restored-libraries')),
    );
    verifyRestorePath(directory);
    if (_activationDirectoryKey(p.dirname(directory)) !=
            _activationDirectoryKey(parent) ||
        !_restoreFolder(p.basename(directory)) ||
        _activationDirectoryKey(directory) ==
            _activationDirectoryKey(root.path) ||
        _uncertainActivationDirectories.contains(
          _activationDirectoryKey(directory),
        )) {
      return false;
    }
    final markers = Directory(p.join(container.path, 'library-activations'));
    verifyRestorePath(markers.path);
    final markerType = await FileSystemEntity.type(
      markers.path,
      followLinks: false,
    );
    if (markerType != FileSystemEntityType.notFound) {
      if (markerType != FileSystemEntityType.directory) return false;
      await for (final entry in markers.list(followLinks: false)) {
        verifyRestorePath(entry.path);
        if (entry is! File || _activationId(p.basename(entry.path)) == null) {
          return false;
        }
        if (p.extension(entry.path) == '.pending') continue;
        if (p.extension(entry.path) != '.json' || await entry.length() > 1024) {
          return false;
        }
        final value = jsonDecode(await entry.readAsString());
        if (value is! Map ||
            value['library'] is! String ||
            !_restoreFolder(value['library'] as String)) {
          return false;
        }
        // Every historical publication is protected, not just the newest one.
        if (_activationDirectoryKey(
              p.join(parent, value['library'] as String),
            ) ==
            _activationDirectoryKey(directory)) {
          return false;
        }
      }
    }
    verifyRestorePath(directory);
    final type = await FileSystemEntity.type(directory, followLinks: false);
    if (type == FileSystemEntityType.notFound) return true;
    if (type != FileSystemEntityType.directory) return false;
    await Directory(directory).delete(recursive: true);
    return true;
  }

  Future<void> activate(
    BackupPreview preview, {
    String? expectedActiveLibrary,
    bool Function()? cancelled,
  }) async {
    void checkCancelled() {
      if (cancelled?.call() == true) {
        throw const FormatException('恢复验证已取消');
      }
    }

    checkCancelled();
    final lock = await lockLibraryActivation(container);
    Database? preparedDatabase;
    Object? failure;
    StackTrace? failureStack;
    var published = false;
    void recordFailure(Object error, StackTrace stack) {
      if (published) {
        try {
          developer.log(
            'Restore publication succeeded; resource cleanup failed.',
            name: 'bandu.restore',
            error: error,
            stackTrace: stack,
          );
        } catch (_) {
          // Diagnostics must not interrupt the remaining resource cleanup.
        }
      } else {
        failure ??= error;
        failureStack ??= stack;
      }
    }

    try {
      checkCancelled();
      final directoryKey = _activationDirectoryKey(preview.directory);
      if (_uncertainActivationDirectories.contains(directoryKey)) {
        throw const RestoreActivationUncertain(
          'An earlier publication outcome has not been resolved',
        );
      }
      verifyRestorePath(preview.directory);
      verifyRestorePath(p.join(preview.directory, 'reader.sqlite'));
      verifyRestorePath(p.join(preview.directory, 'validated.json'));
      final parent = p.join(container.path, 'restored-libraries');
      if (p.dirname(preview.directory) != parent ||
          !_restoreFolder(p.basename(preview.directory)) ||
          !await File(p.join(preview.directory, 'validated.json')).exists()) {
        throw const FormatException('恢复目录未校验');
      }
      final active = await activeLibrary(container);
      if (expectedActiveLibrary != null &&
          !p.equals(active.path, expectedActiveLibrary)) {
        throw const FormatException('活动书库已变化，请重新预览恢复');
      }
      if (p.equals(preview.directory, root.path) ||
          p.equals(preview.directory, active.path)) {
        throw const FormatException('不能覆盖当前书库');
      }
      if (preview.includesCredentials && preview.credentials == null) {
        throw const FormatException('备份密钥尚未解锁');
      }
      // Keep the prepared database stable between its seal check and the
      // published activation marker, including asynchronous vault writes.
      final prepared = sqlite3.open(p.join(preview.directory, 'reader.sqlite'));
      preparedDatabase = prepared;
      _configure(prepared);
      prepared.execute('BEGIN IMMEDIATE');
      final expectedSeal = preview.activationSeal;
      if (expectedSeal == null ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(expectedSeal) ||
          expectedSeal !=
              await sealRestoredLibrary(
                preview.directory,
                cancelled: cancelled,
              )) {
        throw const FormatException('恢复结果未校验或已经变化，请重新验证备份');
      }
      final saved = File(p.join(preview.directory, 'validated.json'));
      if (await saved.length() > 16384 ||
          jsonEncode(jsonDecode(await saved.readAsString())) !=
              jsonEncode(preview.metadata)) {
        throw const FormatException('恢复元数据已变化，请重新验证备份');
      }
      checkCancelled();
      if (preview.credentials != null) {
        final directory = Directory(p.join(preview.directory, 'secrets'));
        verifyRestorePath(directory.path);
        final profiles = prepared.select(
          'SELECT id,config FROM api_profiles LIMIT 1001',
        );
        if (profiles.length > 1000 || profiles.any((r) => r['id'] is! String)) {
          throw const FormatException('恢复接口配置无效');
        }
        validateBackupCredentialProfiles(
          profiles.map((r) => r['id'] as String).toSet(),
        );
        for (final row in profiles) {
          final config = jsonDecode(row['config'] as String);
          if (config is! Map<String, dynamic> || config['id'] != row['id']) {
            throw const FormatException('恢复接口配置身份不匹配');
          }
        }
        final vault =
            restoreVaultFactory?.call(directory) ?? SystemKeyVault(directory);
        final slots = await preview.credentials!.install(vault);
        checkCancelled();
        for (final row in profiles) {
          final slot = slots[row['id']];
          if (slot == null) continue;
          verifyRestorePath(p.join(directory.path, '$slot.secret'));
          final config =
              jsonDecode(row['config'] as String) as Map<String, dynamic>;
          config['credentialRef'] = slot;
          prepared.execute('UPDATE api_profiles SET config=? WHERE id=?', [
            jsonEncode(config),
            row['id'],
          ]);
        }
        // Commit the new key references before exposing the new library. A
        // crash before its activation marker leaves the current library intact.
        final versionBeforeCommit = prepared
            .select('PRAGMA data_version')
            .single
            .values
            .single;
        prepared.execute('COMMIT');
        prepared.execute('BEGIN IMMEDIATE');
        // The synchronous lock handoff must not admit an external prepared-DB
        // commit. Our own commit does not advance this connection's version.
        if (prepared.select('PRAGMA data_version').single.values.single !=
            versionBeforeCommit) {
          throw const FormatException('恢复结果在密钥安装期间发生变化，请重新验证备份');
        }
        final sealed = File(p.join(preview.directory, 'credentials.bin'));
        if (await sealed.exists()) await sealed.delete();
      }
      final markers = Directory(p.join(container.path, 'library-activations'));
      verifyRestorePath(markers.path);
      await markers.create(recursive: true);
      final temporary = await _reserveActivationMarker(markers);
      checkCancelled();
      final payload = jsonEncode({'library': p.basename(preview.directory)});
      await temporary.writeAsString(payload, flush: true);
      // Cancellation wins until this final check. Once rename is submitted,
      // only its specific marker can establish whether publication happened.
      checkCancelled();
      final destination = File(p.setExtension(temporary.path, '.json'));
      _uncertainActivationDirectories.add(directoryKey);
      try {
        await temporary.rename(destination.path);
        published = true;
        _uncertainActivationDirectories.remove(directoryKey);
      } catch (error, stack) {
        final outcome = await _markerPublication(
          destination,
          temporary,
          payload,
        );
        if (outcome == _MarkerPublication.published) {
          published = true;
          _uncertainActivationDirectories.remove(directoryKey);
        } else if (outcome == _MarkerPublication.unpublished) {
          _uncertainActivationDirectories.remove(directoryKey);
          Error.throwWithStackTrace(error, stack);
        } else {
          Error.throwWithStackTrace(RestoreActivationUncertain(error), stack);
        }
      }
      preview.discardCredentials();
    } catch (error, stack) {
      recordFailure(error, stack);
    } finally {
      try {
        preparedDatabase?.close();
      } catch (error, stack) {
        recordFailure(error, stack);
      }
      try {
        await lock.unlock();
      } catch (error, stack) {
        recordFailure(error, stack);
      }
      try {
        await lock.close();
      } catch (error, stack) {
        recordFailure(error, stack);
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  }
}

Future<File> _createInWorker(
  String snapshot,
  String root,
  String work,
  BackupCredentials? credentials,
) => Isolate.run(() => _createBackup(snapshot, root, work, credentials));
Future<BackupPreview> _inspectInWorker(
  String source,
  String container,
  String? password,
) => Isolate.run(() => _inspect(source, container, password));

void _configure(Database db) {
  db.execute('PRAGMA busy_timeout=5000');
  db.execute('PRAGMA cache_size=-8192');
  db.execute('PRAGMA temp_store=FILE');
  db.execute('PRAGMA trusted_schema=OFF');
}

/// Strip only the recognized profile fields, one row at a time. Historical
/// results preserve their logical profile/configuration but never a device key.
void _removeDeviceCredentialRefs(Database db) {
  const fields = {
    'api_profiles': 'config',
    'ai_explanations': 'profile',
    'analysis_outputs': 'profile_json',
    'report_versions': 'profile_json',
  };
  for (final entry in fields.entries) {
    if (db.select("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [
      entry.key,
    ]).isEmpty) {
      continue;
    }
    int? after;
    while (true) {
      final rows = db.select(
        'SELECT rowid AS sequence,${entry.value} AS value FROM ${entry.key} ${after == null ? '' : 'WHERE rowid>?'} ORDER BY rowid LIMIT 1',
        after == null ? [] : [after],
      );
      if (rows.isEmpty) break;
      after = rows.single['sequence'] as int;
      final raw = rows.single['value'];
      if (raw is! String) {
        throw const FormatException('备份接口快照格式无效');
      }
      final value = jsonDecode(raw);
      if (value is! Map<String, dynamic>) {
        throw const FormatException('备份接口快照格式无效');
      }
      if (value.containsKey('credentialRef')) {
        value.remove('credentialRef');
        db.execute('UPDATE ${entry.key} SET ${entry.value}=? WHERE rowid=?', [
          jsonEncode(value),
          after,
        ]);
      }
    }
  }
}

String _portable(int id, String original) {
  final extension = p.extension(original).toLowerCase();
  final name = 'originals/$id$extension';
  if (!_original.hasMatch(name)) throw const FormatException('不支持的原书格式');
  return name;
}

void _validateCoverFile(String path) {
  final file = File(path).openSync();
  try {
    if (file.lengthSync() > 2 * 1024 * 1024) {
      throw const FormatException('封面文件过大');
    }
    final head = file.readSync(24);
    if (head.length != 24 ||
        head[0] != 137 ||
        ascii.decode(head.sublist(1, 4)) != 'PNG' ||
        ascii.decode(head.sublist(12, 16)) != 'IHDR') {
      throw const FormatException('封面不是有效PNG');
    }
    final bytes = ByteData.sublistView(head);
    final width = bytes.getUint32(16, Endian.big),
        height = bytes.getUint32(20, Endian.big);
    if (width < 1 || width > 320 || height < 1 || height > 480) {
      throw const FormatException('封面尺寸超出范围');
    }
  } finally {
    file.closeSync();
  }
}

void _validateOriginalFingerprints(Database db) {
  final columns = db
      .select('PRAGMA table_info(original_fingerprints)')
      .map((r) => r['name'])
      .toSet();
  if (!columns.containsAll({'book_id', 'name', 'format', 'bytes', 'sha256'})) {
    throw const FormatException('备份缺少原文件版本结构，未处理');
  }
  if ((db.select('SELECT count(*) n FROM original_fingerprints').single['n']
              as int) >
          _maxBooks ||
      db
          .select(
            "SELECT 1 FROM original_fingerprints WHERE typeof(book_id)<>'integer' OR book_id<=0 OR typeof(bytes)<>'integer' OR bytes<0 OR typeof(name)<>'text' OR length(name)>1024 OR typeof(format)<>'text' OR format NOT IN ('txt','md','epub','pdf','comic') OR typeof(sha256)<>'text' OR length(sha256)<>64 OR sha256 GLOB '*[^0-9a-f]*' OR book_id NOT IN (SELECT id FROM books) LIMIT 1",
          )
          .isNotEmpty ||
      db
          .select(
            'SELECT book_id FROM original_fingerprints GROUP BY book_id HAVING count(*)>1 LIMIT 1',
          )
          .isNotEmpty) {
    throw const FormatException('备份中的原文件版本资料无效，未处理');
  }
}

void _validateSummaryEdits(Database db) {
  final columns = db
      .select('PRAGMA table_info(idea_summary_edits)')
      .map((r) => r['name'])
      .toSet();
  if (!columns.containsAll({'id', 'run_id', 'body', 'created'})) {
    throw const FormatException('备份缺少灵感整理稿结构');
  }
  if (db
      .select(
        "SELECT 1 FROM idea_summary_edits e LEFT JOIN idea_runs r ON r.id=e.run_id WHERE typeof(e.id)<>'integer' OR e.id<=0 OR typeof(e.run_id)<>'integer' OR r.id IS NULL OR r.kind<>'summary' OR typeof(e.body)<>'text' OR length(e.body)=0 OR length(CAST(e.body AS BLOB))>256000 OR typeof(e.created)<>'text' OR length(e.created)>100 LIMIT 1",
      )
      .isNotEmpty) {
    throw const FormatException('备份中的灵感整理稿无效');
  }
  var last = 0;
  while (true) {
    final rows = db.select(
      'SELECT id,body FROM idea_summary_edits WHERE id>? ORDER BY id LIMIT 20',
      [last],
    );
    if (rows.isEmpty) break;
    for (final row in rows) {
      last = row['id'] as int;
      if ((row['body'] as String).length > 64000) {
        throw const FormatException('备份中的灵感整理稿超出长度限制');
      }
    }
  }
  if (db
      .select(
        "SELECT 1 FROM idea_drafts d WHERE d.name LIKE 'summary-edit:%' AND (typeof(d.body)<>'text' OR length(CAST(d.body AS BLOB))>256000 OR NOT EXISTS(SELECT 1 FROM idea_runs r WHERE d.name='summary-edit:'||r.id AND r.kind='summary')) LIMIT 1",
      )
      .isNotEmpty) {
    throw const FormatException('备份中的整理草稿无效');
  }
  var lastDraft = 0;
  while (true) {
    final drafts = db.select(
      "SELECT rowid rid,body FROM idea_drafts WHERE name LIKE 'summary-edit:%' AND rowid>? ORDER BY rowid LIMIT 20",
      [lastDraft],
    );
    if (drafts.isEmpty) break;
    for (final draft in drafts) {
      lastDraft = draft['rid'] as int;
      if ((draft['body'] as String).length > 64000) {
        throw const FormatException('备份中的整理草稿超出长度限制');
      }
    }
  }
}

void _validateEpubChapterDocuments(Database db) {
  for (final pair in const [
    ['epub_chapter_documents', 'chapters'],
    ['epub_chapter_documents_undo', 'chapter_undo'],
  ]) {
    final columns = db
        .select('PRAGMA table_info(${pair[0]})')
        .map((r) => r['name'])
        .toSet();
    if (!columns.containsAll(['book_id', 'chapter_ordinal', 'document'])) {
      throw const FormatException('备份缺少 EPUB 章节文档关系，未恢复');
    }
    if (db.select(
      '''SELECT 1 FROM ${pair[0]} m LEFT JOIN books b ON b.id=m.book_id
      LEFT JOIN ${pair[1]} c ON c.book_id=m.book_id AND c.ordinal=m.chapter_ordinal
      WHERE b.id IS NULL OR c.book_id IS NULL OR lower(b.path) NOT LIKE '%.epub'
      OR typeof(m.chapter_ordinal)<>'integer' OR m.chapter_ordinal<0
      OR typeof(m.document)<>'text' OR length(m.document)<1 OR length(m.document)>4096
      OR instr(m.document,char(0))>0 OR instr(m.document,char(92))>0
      OR substr(m.document,1,1)='/' OR instr(m.document,':')>0
      OR m.document IN ('.','..') OR m.document LIKE '../%' OR m.document LIKE './%'
      OR m.document LIKE '%/../%' OR m.document LIKE '%/./%'
      OR m.document LIKE '%/..' OR m.document LIKE '%/.' LIMIT 1''',
    ).isNotEmpty) {
      throw const FormatException('备份中的 EPUB 章节文档关系无效，未恢复');
    }
  }
}

int _logicalBookCount(Database db, int schema) {
  if (schema < 28) {
    return db.select('SELECT COUNT(*) n FROM books').single['n'] as int;
  }
  return db.select('''SELECT COUNT(*) n FROM books b WHERE NOT EXISTS(
    SELECT 1 FROM book_versions v JOIN book_families f ON f.id=v.family_id
    WHERE v.book_id=b.id AND f.current_book_id<>b.id)''').single['n']
      as int;
}

void _validateBookVersions(Database db) {
  for (final entry in const {
    'book_families': ['id', 'current_book_id'],
    'book_versions': [
      'book_id',
      'family_id',
      'revision',
      'created',
      'parent_book_id',
    ],
  }.entries) {
    if (!db
        .select('PRAGMA table_info(${entry.key})')
        .map((r) => r['name'])
        .toSet()
        .containsAll(entry.value)) {
      throw const FormatException('备份缺少完整的原文版本关系');
    }
  }
  final bad = db.select(
    '''SELECT 1 FROM book_versions v LEFT JOIN books b ON b.id=v.book_id
    LEFT JOIN book_families f ON f.id=v.family_id
    LEFT JOIN book_versions parent ON parent.book_id=v.parent_book_id
    WHERE b.id IS NULL OR f.id IS NULL OR f.current_book_id IS NULL
    OR typeof(v.revision)<>'integer' OR v.revision<1 OR v.revision>2147483647
    OR typeof(v.created)<>'text' OR length(v.created)>64
    OR (v.parent_book_id IS NOT NULL AND (parent.book_id IS NULL OR parent.family_id<>v.family_id OR parent.revision>=v.revision))
    LIMIT 1''',
  ).isNotEmpty;
  final wrongHead = db.select(
    '''SELECT 1 FROM book_families f
    WHERE EXISTS(SELECT 1 FROM book_versions v WHERE v.family_id=f.id)
    AND NOT EXISTS(SELECT 1 FROM book_versions v WHERE v.family_id=f.id AND v.book_id=f.current_book_id
      AND v.revision=(SELECT MAX(revision) FROM book_versions last WHERE last.family_id=f.id)) LIMIT 1''',
  ).isNotEmpty;
  if (bad ||
      wrongHead ||
      db
          .select(
            'SELECT 1 FROM book_versions GROUP BY family_id,revision HAVING count(*)>1 LIMIT 1',
          )
          .isNotEmpty ||
      db
          .select(
            'SELECT 1 FROM book_versions GROUP BY book_id HAVING count(*)>1 LIMIT 1',
          )
          .isNotEmpty) {
    throw const FormatException('备份中的原文版本关系无效，未恢复');
  }
}

/// Shared semantic gate for an offline selective-restore result. Imported
/// triggers are never trusted; source data has already passed archive checks.
void validateRestoredLibraryData(Database db) {
  if (db.select('PRAGMA quick_check').any((r) => r.values.single != 'ok') ||
      db.select('PRAGMA foreign_key_check').isNotEmpty) {
    throw const FormatException('合并后的书库关系不完整，当前书库保留');
  }
  _validateOriginalFingerprints(db);
  _validateSummaryEdits(db);
  _validateEpubChapterDocuments(db);
  _validateBookVersions(db);
  validateIdeaContexts(db);
  validateContentRemovals(db);
  validateRestoreUsage(db);
  validateShelfMetadata(db);
  validateCompanionTemplates(db);
}

Future<File> _createBackup(
  String snapshot,
  String root,
  String work,
  BackupCredentials? credentials,
) async {
  final mapping = File(p.join(work, 'files.jsonl'));
  final mapSink = mapping.openWrite();
  final db = sqlite3.open(snapshot);
  late Map<String, dynamic> metadata;
  try {
    _configure(db);
    final schema = db.select('PRAGMA user_version').single.values.single as int;
    if (schema >= 30) {
      // This is the private VACUUM snapshot, never the live library. Archives
      // carry data only; ReaderStore reinstalls its trusted guards on open.
      for (final name in contentRemovalTriggerNames) {
        db.execute('DROP TRIGGER IF EXISTS "$name"');
      }
    }
    if (schema >= 25) _validateOriginalFingerprints(db);
    if (schema >= 26) _validateSummaryEdits(db);
    if (schema >= 27) _validateEpubChapterDocuments(db);
    if (schema >= 28) _validateBookVersions(db);
    if (schema >= 29) validateIdeaContexts(db);
    if (schema >= 30) validateContentRemovals(db);
    if (schema >= 31) validateRestoreUsage(db);
    if (schema >= 32) validateShelfMetadata(db);
    validateCompanionTemplates(db);
    if (credentials != null) {
      final profiles = db
          .select('SELECT id FROM api_profiles LIMIT 1001')
          .map((r) => r['id'])
          .toSet();
      if (profiles.any((id) => id is! String)) {
        throw const FormatException('接口编号无效');
      }
      validateBackupCredentialProfiles(profiles.cast<String>());
      if (profiles.length > 1000 ||
          !profiles.containsAll(credentials.profileIds)) {
        throw const FormatException('密钥与接口配置不匹配或数量超限');
      }
    }
    final capturedConfigs = credentials?.profileConfigs;
    if (capturedConfigs != null) {
      final rows = db.select(
        'SELECT id,config FROM api_profiles ORDER BY id LIMIT 1001',
      );
      if (rows.length != capturedConfigs.length ||
          rows.any((r) => capturedConfigs[r['id']] != r['config'])) {
        throw const FormatException('接口配置在导出期间已变化，请重新创建备份');
      }
    }
    metadata = {
      'format': 'bandu-library',
      'version': credentials == null ? 1 : 2,
      'schema': schema,
      'created': DateTime.now().toUtc().toIso8601String(),
      'books': db.select('SELECT count(*) n FROM books').single['n'],
      'logicalBooks': _logicalBookCount(db, schema),
      'ideas': db.select('SELECT count(*) n FROM ideas').single['n'],
      'secrets': credentials != null,
      if (credentials != null) 'secretProfiles': credentials.count,
      if (schema >= 10)
        'covers': db
            .select(
              "SELECT count(DISTINCT cover) n FROM book_library WHERE cover<>''",
            )
            .single['n'],
    };
    if ((metadata['books'] as int) > _maxBooks) {
      throw const FormatException('单包最多 100000 本书，请分库备份');
    }
    db.execute('BEGIN IMMEDIATE');
    normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
    _removeDeviceCredentialRefs(db);
    var last = 0;
    while (true) {
      final rows = db.select(
        'SELECT id,path FROM books WHERE id>? ORDER BY id LIMIT 100',
        [last],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        final id = row['id'] as int;
        final source = p.normalize(p.absolute(row['path'] as String));
        final originals = p.normalize(p.absolute(p.join(root, 'originals')));
        final sourceRemoved =
            schema >= 30 &&
            db.select('SELECT 1 FROM removed_sources WHERE book_id=?', [
              id,
            ]).isNotEmpty;
        if (sourceRemoved) {
          // validateContentRemovals has already proved this is an old source
          // with intact identity and no canonical/index payload. Do not include
          // a shared file under this removed source's portable identity.
          final name = _portable(id, source);
          final format = db.select(
            'SELECT format FROM original_fingerprints WHERE book_id=?',
            [id],
          ).single['format'];
          if (!p.isWithin(originals, source) ||
              format != sourceFormatForName(source)) {
            throw const FormatException('已清理旧原文的托管路径或格式无效');
          }
          db.execute(
            'UPDATE chapter_undo_meta SET source_path=? WHERE book_id=? AND source_path=?',
            [name, id, row['path']],
          );
          db.execute('UPDATE books SET path=? WHERE id=?', [name, id]);
          last = id;
          continue;
        }
        if (!p.isWithin(originals, source) ||
            FileSystemEntity.typeSync(source, followLinks: false) !=
                FileSystemEntityType.file) {
          throw const FormatException('原书缺失或不在书库内，未生成不完整备份');
        }
        final name = _portable(id, source);
        if (schema >= 14) {
          final pdf = db.select(
            'SELECT source_path FROM pdf_documents WHERE book_id=?',
            [id],
          );
          if (pdf.isNotEmpty && pdf.single['source_path'] != row['path']) {
            throw const FormatException('PDF 索引来源不匹配，未生成不完整备份');
          }
          db.execute('UPDATE pdf_documents SET source_path=? WHERE book_id=?', [
            name,
            id,
          ]);
        }
        final fingerprint = schema >= 25
            ? db.select(
                'SELECT bytes,sha256,format FROM original_fingerprints WHERE book_id=?',
                [id],
              ).firstOrNull
            : null;
        if (fingerprint != null &&
            fingerprint['format'] != sourceFormatForName(source)) {
          throw const FormatException('原文件格式与版本指纹不一致，未生成备份');
        }
        mapSink.writeln(
          jsonEncode({
            'name': name,
            'source': source,
            if (fingerprint != null) 'expectedLength': fingerprint['bytes'],
            if (fingerprint != null) 'expectedSha256': fingerprint['sha256'],
          }),
        );
        if (schema >= 12) {
          db.execute(
            '''UPDATE chapter_undo_meta SET source_path=? WHERE book_id=? AND source_path=?
          AND units=(SELECT units FROM books WHERE id=?) AND blocks=(SELECT blocks FROM books WHERE id=?)''',
            [name, id, row['path'], id, id],
          );
        }
        db.execute('UPDATE books SET path=? WHERE id=?', [name, id]);
        last = id;
      }
      await mapSink.flush();
    }
    if (schema >= 10) {
      var lastCover = '';
      while (true) {
        final covers = db.select(
          "SELECT DISTINCT cover FROM book_library WHERE cover>? ORDER BY cover LIMIT 100",
          [lastCover],
        );
        if (covers.isEmpty) break;
        for (final row in covers) {
          final name = 'covers/${row['cover']}';
          if (!_cover.hasMatch(name)) throw const FormatException('封面路径无效');
          final source = p.join(root, 'covers', row['cover'] as String);
          if (FileSystemEntity.typeSync(source, followLinks: false) !=
              FileSystemEntityType.file) {
            throw const FormatException('封面文件缺失，未生成不完整备份');
          }
          _validateCoverFile(source);
          mapSink.writeln(jsonEncode({'name': name, 'source': source}));
          lastCover = row['cover'] as String;
        }
        await mapSink.flush();
      }
      // Queued deletions refer to files omitted from the portable archive.
      db.execute('DELETE FROM file_cleanup');
    }
    // A snapshot is a paused copy; the original session remains untouched.
    db.execute(
      "UPDATE ai_explanations SET status='paused' WHERE status='running'",
    );
    db.execute("UPDATE idea_runs SET status='paused' WHERE status='running'");
    if (schema >= 14) {
      db.execute(
        "UPDATE pdf_documents SET status='paused' WHERE status IN ('pending','running')",
      );
    }
    db.execute('COMMIT');
  } finally {
    db.close();
    await mapSink.close();
  }
  final output = File(
    p.join(work, 'bandu-${DateTime.now().millisecondsSinceEpoch}.bandu'),
  );
  final sink = output.openWrite();
  try {
    sink.add(ascii.encode(_magic));
    _header(sink, metadata);
    var count = 0;
    Future<String> entry(
      String name,
      File file, {
      int? expectedLength,
      String? expectedSha256,
    }) async {
      final length = await file.length();
      final digest = await sha256.bind(file.openRead()).first;
      if ((expectedLength != null && expectedLength != length) ||
          (expectedSha256 != null && expectedSha256 != '$digest')) {
        throw const FormatException('原文件与已记录版本不一致，未生成备份');
      }
      _header(sink, {'name': name, 'length': length, 'sha256': '$digest'});
      await sink.addStream(file.openRead());
      count++;
      return '$digest';
    }

    final databaseSha256 = await entry('reader.sqlite', File(snapshot));
    await for (final line
        in mapping
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final item = jsonDecode(line) as Map;
      await entry(
        item['name'] as String,
        File(item['source'] as String),
        expectedLength: item['expectedLength'] as int?,
        expectedSha256: item['expectedSha256'] as String?,
      );
    }
    if (credentials != null) {
      final payload = await credentials.seal(databaseSha256);
      _header(sink, {
        'name': 'credentials.bin',
        'length': payload.length,
        'sha256': '${sha256.convert(payload)}',
      });
      sink.add(payload);
      await sink.flush();
      count++;
    }
    _header(sink, {'end': count});
    await sink.flush();
  } finally {
    await sink.close();
  }
  return output;
}

void _header(IOSink sink, Map<String, dynamic> value) {
  final bytes = utf8.encode(jsonEncode(value));
  if (bytes.length > 8192) throw const FormatException('备份头过长');
  final size = ByteData(4)..setUint32(0, bytes.length, Endian.little);
  sink.add(size.buffer.asUint8List());
  sink.add(bytes);
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

Future<BackupPreview> _inspect(
  String source,
  String container,
  String? password,
) async {
  final parent = Directory(p.join(container, 'restored-libraries'));
  verifyRestorePath(parent.path);
  await parent.create(recursive: true);
  final root = await parent.createTemp('restore-');
  RandomAccessFile? opened;
  var success = false;
  RestoredBackupCredentials? restoredCredentials;
  String? portableSnapshotSha;
  try {
    final archiveSha = '${await sha256.bind(File(source).openRead()).first}';
    final input = await File(source).open();
    opened = input;
    final total = await input.length();
    Future<Uint8List> exact(int count) async {
      final data = await input.read(count);
      if (data.length != count) throw const FormatException('备份文件被截断');
      return data;
    }

    Future<Map<String, dynamic>> header() async {
      final length = ByteData.sublistView(await exact(4))
          .getUint32(0, Endian.little);
      if (length < 2 || length > 8192) throw const FormatException('备份头损坏');
      return jsonDecode(utf8.decode(await exact(length)))
          as Map<String, dynamic>;
    }

    if (ascii.decode(await exact(8)) != _magic) {
      throw const FormatException('不是伴读备份包');
    }
    final meta = await header();
    final hasCredentials = meta['version'] == 2 && meta['secrets'] == true;
    if (meta['format'] != 'bandu-library' ||
        !(meta['version'] == 1 && meta['secrets'] == false || hasCredentials) ||
        (meta['schema'] is! int ||
            (meta['schema'] as int) < 9 ||
            (meta['schema'] as int) > readerSchemaVersion) ||
        (hasCredentials &&
            (meta['secretProfiles'] is! int ||
                (meta['secretProfiles'] as int) < 0 ||
                (meta['secretProfiles'] as int) > 1000)) ||
        meta['books'] is! int ||
        meta['ideas'] is! int ||
        (meta['books'] as int) < 0 ||
        (meta['books'] as int) > _maxBooks ||
        (meta.containsKey('logicalBooks') &&
            (meta['logicalBooks'] is! int ||
                (meta['logicalBooks'] as int) < 0 ||
                (meta['logicalBooks'] as int) > (meta['books'] as int))) ||
        (meta['ideas'] as int) < 0) {
      throw const FormatException('不支持的备份版本或元数据');
    }
    if (hasCredentials && password == null) {
      throw const FormatException('含密钥备份需要密码，请使用原始密码备份包');
    }
    final coverCount = meta['schema'] == 9 ? 0 : meta['covers'];
    if (coverCount is! int ||
        coverCount < 0 ||
        coverCount > (meta['books'] as int)) {
      throw const FormatException('封面数量无效');
    }
    final names = <String>{};
    while (true) {
      final item = await header();
      if (item.containsKey('end')) {
        if (item['end'] != names.length || await input.position() != total) {
          throw const FormatException('备份目录或结尾损坏');
        }
        break;
      }
      final name = item['name'];
      final length = item['length'];
      final hash = item['sha256'];
      if (name is! String ||
          (name != 'reader.sqlite' &&
              !(hasCredentials && name == 'credentials.bin') &&
              !_original.hasMatch(name) &&
              !_cover.hasMatch(name)) ||
          !names.add(name) ||
          names.length > _maxEntries + (hasCredentials ? 1 : 0) ||
          length is! int ||
          length < 0 ||
          (name.startsWith('covers/') && length > 2 * 1024 * 1024) ||
          (name == 'credentials.bin' &&
              length > backupCredentialsMaxSealedBytes) ||
          length > total - await input.position() ||
          hash is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) {
        throw const FormatException('备份条目无效或重复');
      }
      final target = File(p.joinAll([root.path, ...name.split('/')]));
      await target.parent.create(recursive: true);
      final out = await target.open(mode: FileMode.write);
      final digest = _DigestSink();
      final hashing = sha256.startChunkedConversion(digest);
      try {
        var remaining = length;
        while (remaining > 0) {
          final chunk = await exact(remaining.clamp(1, 65536));
          hashing.add(chunk);
          await out.writeFrom(chunk);
          remaining -= chunk.length;
        }
        hashing.close();
        await out.flush();
        if ('${digest.value}' != hash) {
          throw const FormatException('备份校验失败，文件可能损坏');
        }
      } finally {
        await out.close();
      }
      if (name.startsWith('covers/')) _validateCoverFile(target.path);
      if (name == 'reader.sqlite') portableSnapshotSha = hash;
    }
    if (!names.contains('reader.sqlite') ||
        names.length >
            (meta['books'] as int) +
                coverCount +
                1 +
                (hasCredentials ? 1 : 0) ||
        (hasCredentials && !names.contains('credentials.bin'))) {
      throw const FormatException('原书或数据库缺失');
    }
    final db = sqlite3.open(p.join(root.path, 'reader.sqlite'));
    try {
      _configure(db);
      if (db.select('PRAGMA user_version').single.values.single !=
              meta['schema'] ||
          db.select('PRAGMA quick_check').any((r) => r.values.single != 'ok') ||
          db.select('PRAGMA foreign_key_check').isNotEmpty ||
          db
              .select(
                "SELECT name FROM sqlite_master WHERE type IN ('trigger','view')",
              )
              .isNotEmpty ||
          db.select('SELECT count(*) n FROM books').single['n'] !=
              meta['books'] ||
          db.select('SELECT count(*) n FROM ideas').single['n'] !=
              meta['ideas']) {
        throw const FormatException('备份数据库不完整或版本不兼容');
      }
      if ((meta['schema'] as int) >= 21) {
        const expected = {
          'epub_documents': ['id', 'book_id', 'path'],
          'epub_anchors': ['book_id', 'document_id', 'fragment', 'start'],
          'epub_links': [
            'id',
            'book_id',
            'source_document_id',
            'target_document_id',
            'start',
            'end',
            'fragment',
            'noteref',
          ],
          'epub_navigation': [
            'book_id',
            'ordinal',
            'parent',
            'depth',
            'title',
            'document_id',
            'fragment',
          ],
          'epub_navigation_state': ['book_id', 'version', 'notice'],
        };
        for (final entry in expected.entries) {
          final columns = db
              .select('PRAGMA table_info(${entry.key})')
              .map((r) => r['name'])
              .toSet();
          if (!columns.containsAll(entry.value)) {
            throw const FormatException('备份缺少完整的阅读导航数据结构，未恢复');
          }
        }
      }
      if ((meta['schema'] as int) >= 22) {
        for (final entry in const {
          'markdown_format': ['book_id', 'version'],
          'markdown_blocks': ['book_id', 'ordinal', 'config'],
          'markdown_assets': ['book_id', 'target', 'bytes', 'sha256', 'notice'],
        }.entries) {
          final columns = db
              .select('PRAGMA table_info(${entry.key})')
              .map((r) => r['name'])
              .toSet();
          if (!columns.containsAll(entry.value)) {
            throw const FormatException('备份缺少 Markdown 排版或图片结构，未恢复');
          }
        }
        if (db
                .select(
                  'SELECT 1 FROM markdown_format WHERE version NOT IN (1,2,3) LIMIT 1',
                )
                .isNotEmpty ||
            db
                .select(
                  'SELECT 1 FROM markdown_blocks WHERE length(config)>262144 OR ordinal<0 LIMIT 1',
                )
                .isNotEmpty ||
            db.select(
              '''SELECT 1 FROM markdown_assets WHERE length(target)<1 OR length(target)>4096
              OR length(notice)>1000 OR length(bytes)>8388608 OR (bytes IS NOT NULL AND (typeof(bytes)<>'blob' OR length(sha256)<>64)) LIMIT 1''',
            ).isNotEmpty ||
            db.select(
              '''SELECT 1 FROM markdown_assets GROUP BY book_id HAVING count(*)>4096 OR sum(length(bytes))>268435456 LIMIT 1''',
            ).isNotEmpty) {
          throw const FormatException('备份中的 Markdown 资源超出支持范围，未恢复');
        }
      }
      if ((meta['schema'] as int) >= 25) _validateOriginalFingerprints(db);
      if ((meta['schema'] as int) >= 26) _validateSummaryEdits(db);
      if ((meta['schema'] as int) >= 27) _validateEpubChapterDocuments(db);
      if ((meta['schema'] as int) >= 28) _validateBookVersions(db);
      if ((meta['schema'] as int) >= 29) validateIdeaContexts(db);
      if ((meta['schema'] as int) >= 30) validateContentRemovals(db);
      if ((meta['schema'] as int) >= 31) validateRestoreUsage(db);
      if ((meta['schema'] as int) >= 32) validateShelfMetadata(db);
      validateCompanionTemplates(db);
      final removedSources = (meta['schema'] as int) >= 30
          ? db.select('SELECT count(*) n FROM removed_sources').single['n']
                as int
          : 0;
      // Derive omissions from validated database identities, never an
      // unauthenticated header count or arbitrary missing archive files.
      if (names.length !=
          (meta['books'] as int) -
              removedSources +
              coverCount +
              1 +
              (hasCredentials ? 1 : 0)) {
        throw const FormatException('原书文件条目与已核验的清理状态不匹配');
      }
      final logicalBooks = _logicalBookCount(db, meta['schema'] as int);
      if (meta.containsKey('logicalBooks') &&
          meta['logicalBooks'] != logicalBooks) {
        throw const FormatException('备份书籍与原文版本数量不一致，未恢复');
      }
      // Older archives omitted the logical count. Compute it from the
      // validated database rather than trusting display metadata.
      meta['logicalBooks'] = logicalBooks;
      if ((meta['schema'] as int) >= 24) {
        final columns = db
            .select('PRAGMA table_info(local_fonts)')
            .map((r) => r['name'])
            .toSet();
        if (!columns.containsAll({'id', 'name', 'bytes'})) {
          throw const FormatException('备份缺少本地字体结构，未恢复');
        }
        final totals = db
            .select(
              'SELECT count(*) n,COALESCE(sum(length(bytes)),0) size FROM local_fonts',
            )
            .single;
        if ((totals['n'] as int) > 128 ||
            (totals['size'] as int) > localFontCollectionBytes ||
            db.select(
              "SELECT 1 FROM local_fonts WHERE length(id)<>70 OR substr(id,1,6)<>'local:' OR length(bytes)>? OR typeof(bytes)<>? OR length(name)<1 OR length(name)>120 LIMIT 1",
              [localFontMaxBytes, 'blob'],
            ).isNotEmpty) {
          throw const FormatException('备份字体库超出支持范围，未恢复');
        }
        // One bounded blob at a time; never materialize the entire font library.
        String cursor = '';
        while (true) {
          final rows = db.select(
            'SELECT id,bytes FROM local_fonts WHERE id>? ORDER BY id LIMIT 1',
            [cursor],
          );
          if (rows.isEmpty) break;
          final row = rows.single, bytes = rows.single['bytes'] as Uint8List;
          cursor = row['id'] as String;
          if (!isLocalFont(cursor) ||
              cursor != 'local:${sha256.convert(bytes)}') {
            throw const FormatException('备份中的字体校验失败，未恢复');
          }
          validateLocalFont(bytes);
        }
      }
      if (hasCredentials) {
        final profiles = db
            .select('SELECT id FROM api_profiles LIMIT 1001')
            .map((r) => r['id'])
            .toList();
        if (profiles.length > 1000 || profiles.any((id) => id is! String)) {
          throw const FormatException('备份接口配置数量或编号无效');
        }
        validateBackupCredentialProfiles(profiles.cast<String>().toSet());
        final payload = await File(p.join(root.path, 'credentials.bin'))
            .readAsBytes();
        restoredCredentials = await openBackupCredentials(
          payload,
          password!,
          portableSnapshotSha!,
          profiles.cast<String>().toSet(),
        );
        if (restoredCredentials.count != meta['secretProfiles'] ||
            !names.remove('credentials.bin')) {
          throw const FormatException('备份密钥数量不匹配');
        }
      }
      db.execute('BEGIN IMMEDIATE');
      normalizeReplyDraftIdentitiesInPrivateSnapshot(db);
      _removeDeviceCredentialRefs(db);
      var last = 0;
      while (true) {
        final rows = db.select(
          'SELECT id,path FROM books WHERE id>? ORDER BY id LIMIT 100',
          [last],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          final id = row['id'] as int;
          final path = row['path'] as String;
          final sourceRemoved =
              (meta['schema'] as int) >= 30 &&
              db.select('SELECT 1 FROM removed_sources WHERE book_id=?', [
                id,
              ]).isNotEmpty;
          if (path != _portable(id, path) ||
              (sourceRemoved ? names.contains(path) : !names.remove(path))) {
            throw const FormatException('数据库原书路径不匹配');
          }
          final installedPath = p.joinAll([root.path, ...path.split('/')]);
          if (sourceRemoved &&
              await FileSystemEntity.type(installedPath, followLinks: false) !=
                  FileSystemEntityType.notFound) {
            throw const FormatException('已清理旧来源不应携带原文件');
          }
          if ((meta['schema'] as int) >= 25) {
            final fingerprints = db.select(
              'SELECT bytes,sha256,format FROM original_fingerprints WHERE book_id=?',
              [id],
            );
            if (fingerprints.isNotEmpty) {
              final expected = fingerprints.single,
                  original = File(installedPath);
              final digest = sourceRemoved
                  ? null
                  : await sha256.bind(original.openRead()).first;
              if (expected['format'] != sourceFormatForName(path) ||
                  !sourceRemoved &&
                      (await original.length() != expected['bytes'] ||
                          '$digest' != expected['sha256'])) {
                throw const FormatException('备份中的原文与版本指纹不一致，未恢复');
              }
            }
          }
          if ((meta['schema'] as int) >= 14) {
            final pdf = db.select(
              'SELECT source_path FROM pdf_documents WHERE book_id=?',
              [id],
            );
            if (pdf.isNotEmpty && pdf.single['source_path'] != path) {
              throw const FormatException('PDF 索引路径与原书不匹配');
            }
            db.execute(
              'UPDATE pdf_documents SET source_path=? WHERE book_id=?',
              [installedPath, id],
            );
          }
          if ((meta['schema'] as int) >= 12) {
            db.execute(
              'UPDATE chapter_undo_meta SET source_path=? WHERE book_id=? AND source_path=?',
              [installedPath, id, path],
            );
          }
          db.execute('UPDATE books SET path=? WHERE id=?', [installedPath, id]);
          last = id;
        }
      }
      if ((meta['schema'] as int) >= 10) {
        if (db
                .select(
                  "SELECT count(DISTINCT cover) n FROM book_library WHERE cover<>''",
                )
                .single['n'] !=
            coverCount) {
          throw const FormatException('数据库封面数量不匹配');
        }
        var cursor = '';
        while (true) {
          final covers = db.select(
            'SELECT DISTINCT cover FROM book_library WHERE cover>? ORDER BY cover LIMIT 100',
            [cursor],
          );
          if (covers.isEmpty) break;
          for (final row in covers) {
            final name = 'covers/${row['cover']}';
            if (!_cover.hasMatch(name) || !names.remove(name)) {
              throw const FormatException('数据库封面缺失');
            }
            cursor = row['cover'] as String;
          }
        }
        db.execute('DELETE FROM file_cleanup');
      }
      if (names.length != 1 || !names.contains('reader.sqlite')) {
        throw const FormatException('存在未登记的书籍或封面');
      }
      db.execute(
        "UPDATE ai_explanations SET status='paused' WHERE status='running'",
      );
      db.execute("UPDATE idea_runs SET status='paused' WHERE status='running'");
      if ((meta['schema'] as int) >= 17) {
        if (db.select(
          '''SELECT 1 FROM ai_usage_attempts u JOIN analysis_jobs j ON j.id=u.analysis_job_id
            WHERE u.book_id IS NULL OR u.book_id<>j.book_id LIMIT 1''',
        ).isNotEmpty) {
          throw const FormatException('解析用量归属不匹配');
        }
        db.execute(
          "UPDATE analysis_jobs SET status='paused' WHERE status IN ('preparing','waiting','running')",
        );
        db.execute(
          "UPDATE analysis_outputs SET status='paused' WHERE status='running'",
        );
        db.execute(
          "UPDATE analysis_segments SET status='failed' WHERE status='running'",
        );
      }
      db.execute('COMMIT');
    } finally {
      db.close();
    }
    if ('${await sha256.bind(File(source).openRead()).first}' != archiveSha) {
      throw const FormatException('备份文件在验证期间发生变化');
    }
    meta['archiveSha256'] = archiveSha;
    await File(p.join(root.path, 'validated.json'))
        .writeAsString(jsonEncode(meta), flush: true);
    final activationSeal = await sealRestoredLibrary(root.path);
    success = true;
    return BackupPreview(
      root.path,
      meta,
      total,
      credentials: restoredCredentials,
      activationSeal: activationSeal,
    );
  } finally {
    await opened?.close();
    if (!success) restoredCredentials?.discard();
    if (!success && await root.exists()) await root.delete(recursive: true);
  }
}
