import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

abstract interface class KeyVault {
  Future<String?> read(String id);
  Future<void> write(String id, String value);
  Future<void> delete(String id);
}

/// Optional capability for staging a new, unpublished immutable slot. A failed
/// write must clean up only a slot created by this call, never an existing one.
abstract interface class NewCredentialVault {
  Future<void> writeNew(String id, String value);
}

class CredentialSlotExists implements Exception {
  const CredentialSlotExists();
}

/// Optional capability for persistent vaults. The opaque revision must change
/// whenever the stored credential changes, including deletion. Existing custom
/// vaults keep the original interface; they own their concurrent-read semantics.
abstract interface class CredentialVersionedVault {
  Future<Object> credentialVersion(String id);
}

class _CipherVersion {
  const _CipherVersion(this.digest, this.epoch);
  final String? digest;
  final int epoch;
  @override
  bool operator ==(Object other) =>
      other is _CipherVersion && digest == other.digest && epoch == other.epoch;
  @override
  int get hashCode => Object.hash(digest, epoch);
}

class CapturedCredential {
  CapturedCredential._(
    this.key,
    this._vault,
    this._id,
    this._version,
    this._localEpoch,
  );
  final String? key;
  final KeyVault _vault;
  final String _id;
  final Object? _version;
  final int? _localEpoch;

  /// Run after asynchronous source/profile checks and immediately before each
  /// transport attempt. Never print the plaintext or opaque ciphertext revision.
  Future<void> requireCurrent() async {
    final vault = _vault;
    if (vault is! CredentialVersionedVault) return;
    try {
      if (await (vault as CredentialVersionedVault).credentialVersion(_id) !=
          _version) {
        throw StateError('接口密钥已变化，请手动重试；未发送旧密钥请求');
      }
      // Same-vault writes bump before their first encryption/file await.
      // Recheck synchronously after the version read and file-close awaits.
      if (vault is SystemKeyVault && (vault._epochs[_id] ?? 0) != _localEpoch) {
        throw StateError('接口密钥已变化，请手动重试；未发送旧密钥请求');
      }
    } catch (_) {
      throw StateError('接口密钥已变化或无法核验，请手动重试；未发送旧密钥请求');
    }
  }
}

Future<CapturedCredential> captureCredential(KeyVault vault, String id) async {
  final localEpoch = vault is SystemKeyVault ? vault._epochs[id] ?? 0 : null;
  Object? version;
  if (vault is CredentialVersionedVault) {
    try {
      version = await (vault as CredentialVersionedVault).credentialVersion(id);
    } catch (_) {
      throw StateError('接口密钥无法核验，请重新保存密钥后手动重试');
    }
  }
  final captured = CapturedCredential._(
    await vault.read(id),
    vault,
    id,
    version,
    localEpoch,
  );
  // Decryption itself can await an OS channel while a replacement is saved.
  await captured.requireCurrent();
  return captured;
}

/// Files contain OS-encrypted ciphertext only. Never part of the book database.
class SystemKeyVault
    implements KeyVault, CredentialVersionedVault, NewCredentialVault {
  SystemKeyVault(this.directory);
  final Directory directory;
  final _epochs = <String, int>{};
  static const channel = MethodChannel('dev.bandu/secure');
  File _file(String id) {
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
      throw const FormatException('无效的接口编号');
    }
    return File(p.join(directory.path, '$id.secret'));
  }

  @override
  Future<Object> credentialVersion(String id) async {
    try {
      final epoch = _epochs[id] ?? 0;
      final file = _file(id);
      if (!await file.exists()) {
        if (epoch != (_epochs[id] ?? 0)) throw StateError('Credential changed');
        return _CipherVersion(null, epoch);
      }
      final input = await file.open();
      try {
        final bytes = await input.read(65537);
        if (bytes.length > 65536) {
          throw StateError('Invalid credential storage');
        }
        if (epoch != (_epochs[id] ?? 0)) throw StateError('Credential changed');
        return _CipherVersion(sha256.convert(bytes).toString(), epoch);
      } finally {
        await input.close();
      }
    } catch (_) {
      throw StateError('系统无法核验密钥，请在 API 池重新输入');
    }
  }

  @override
  Future<String?> read(String id) async {
    final file = _file(id);
    if (!await file.exists()) return null;
    try {
      return await channel.invokeMethod<String>(
        'decrypt',
        await file.readAsString(),
      );
    } catch (_) {
      throw StateError('系统无法解密此密钥，请在 API 池重新输入');
    }
  }

  static void _validateValue(String value) {
    if (value.trim().isEmpty ||
        value.length > 4096 ||
        value.contains(RegExp(r'[\r\n]'))) {
      throw const FormatException('密钥为空、过长或包含换行');
    }
  }

  @override
  Future<void> writeNew(String id, String value) async {
    _validateValue(value);
    final file = _file(id);
    await directory.create(recursive: true);
    try {
      await file.create(exclusive: true);
    } on PathExistsException {
      throw const CredentialSlotExists();
    }
    _epochs[id] = (_epochs[id] ?? 0) + 1;
    try {
      final encrypted = await channel.invokeMethod<String>(
        'encrypt',
        value.trim(),
      );
      if (encrypted == null) throw StateError('系统安全存储不可用，未保存密钥');
      await file.writeAsString(encrypted, flush: true);
    } catch (_) {
      // Exclusive creation proves ownership. A crash may leave an unpublished
      // orphan, which no profile can use.
      try {
        await file.delete();
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<void> write(String id, String value) async {
    _validateValue(value);
    _file(id);
    _epochs[id] = (_epochs[id] ?? 0) + 1;
    final encrypted = await channel.invokeMethod<String>(
      'encrypt',
      value.trim(),
    );
    if (encrypted == null) throw StateError('系统安全存储不可用，未保存密钥');
    await directory.create(recursive: true);
    final file = _file(id);
    final pending = File('${file.path}.pending');
    await pending.writeAsString(encrypted, flush: true);
    await pending.rename(file.path);
  }

  @override
  Future<void> delete(String id) async {
    final file = _file(id);
    _epochs[id] = (_epochs[id] ?? 0) + 1;
    if (await file.exists()) await file.delete();
  }
}
