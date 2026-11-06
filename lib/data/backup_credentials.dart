import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../ai/key_vault.dart';
import 'backup_envelope.dart';

const _magic = 'BANDUK1\n';
const _maxPlainBytes = 2 * 1024 * 1024;
const backupCredentialsMaxSealedBytes = _maxPlainBytes + 4124;
final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');
void validateBackupCredentialProfiles(Set<String> profiles) {
  final folded = profiles.map((id) => id.toLowerCase()).toSet();
  final reserved = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$',
    caseSensitive: false,
  );
  if (profiles.length > 1000 ||
      folded.length != profiles.length ||
      profiles.any(
        (id) => !_identifier.hasMatch(id) || reserved.hasMatch(id),
      )) {
    throw const FormatException('接口编号不适合跨平台密钥备份，可使用不含密钥备份');
  }
}

void _validateValues(Map<String, String> values) {
  validateBackupCredentialProfiles(values.keys.toSet());
  if (values.length > 1000) throw const FormatException('包含密钥的接口数量超过备份上限');
  var units = 0;
  for (final entry in values.entries) {
    final value = entry.value;
    if (!_identifier.hasMatch(entry.key) ||
        value.isEmpty ||
        value.length > 4096 ||
        value.trim() != value ||
        value.contains(RegExp(r'[\r\n]')) ||
        utf8.decode(utf8.encode(value)) != value) {
      throw const FormatException('备份中的接口密钥资料无效');
    }
    units += entry.key.length + value.length;
    if (units > _maxPlainBytes) throw const FormatException('接口密钥资料超过备份上限');
  }
}

Uint8List _random(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

Future<SecretKey> _key(String password, List<int> salt) => Pbkdf2(
  macAlgorithm: Hmac.sha256(),
  iterations: backupEnvelopeIterations,
  bits: 256,
).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);

/// Passwords and values stay in process memory. Dart does not guarantee erasure
/// of immutable string copies; discard releases our references promptly.
class BackupCredentials {
  BackupCredentials(
    Map<String, String> values,
    String password, {
    Map<String, String>? profileConfigs,
  }) : profileConfigs = profileConfigs == null
           ? null
           : Map.unmodifiable(profileConfigs),
       _values = Map.of(values),
       _password = password {
    validateBackupPassword(password);
    _validateValues(_values);
  }

  /// Optional exact source configurations captured with these credentials.
  /// A later VACUUM snapshot must match before it can pair them in an archive.
  final Map<String, String>? profileConfigs;
  final Map<String, String> _values;
  String? _password;
  int get count => _values.length;
  Set<String> get profileIds => _values.keys.toSet();
  void discard() {
    _values.clear();
    _password = null;
  }

  Future<Uint8List> seal(String databaseSha256) async {
    final password = _password;
    if (password == null) throw StateError('密钥资料已释放');
    if (!_digest.hasMatch(databaseSha256)) {
      throw ArgumentError('Invalid snapshot digest');
    }
    final plain = Uint8List.fromList(utf8.encode(jsonEncode(_values)));
    try {
      if (plain.length > _maxPlainBytes) {
        throw const FormatException('接口密钥资料超过备份上限');
      }
      final salt = _random(16), nonce = _random(12);
      final raw = utf8.encode(
        jsonEncode({
          'format': 'bandu-credentials',
          'version': 1,
          'cipher': 'AES-256-GCM',
          'kdf': 'PBKDF2-HMAC-SHA256',
          'iterations': backupEnvelopeIterations,
          'salt': base64Encode(salt),
          'nonce': base64Encode(nonce),
          'databaseSha256': databaseSha256,
          'plainBytes': plain.length,
          'profiles': count,
        }),
      );
      final length = Uint8List(4)
        ..buffer.asByteData().setUint32(0, raw.length, Endian.little);
      final header = Uint8List.fromList([
        ...ascii.encode(_magic),
        ...length,
        ...raw,
      ]);
      final sealed = await AesGcm.with256bits().encrypt(
        plain,
        secretKey: await _key(password, salt),
        nonce: nonce,
        aad: header,
      );
      return Uint8List.fromList([
        ...header,
        ...sealed.cipherText,
        ...sealed.mac.bytes,
      ]);
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }
}

class RestoredBackupCredentials {
  RestoredBackupCredentials._(Map<String, String> values)
    : _values = values,
      count = values.length;
  final Map<String, String> _values;
  final int count;
  bool _discarded = false;

  /// Returns logical profile IDs mapped to fresh, device-local secret slots.
  /// The caller publishes these references only with the prepared library.
  Future<Map<String, String>> install(KeyVault vault) async {
    if (_discarded) throw StateError('密钥资料已释放，请重新检查备份');
    final slots = <String, String>{};
    final owned = <String>[];
    try {
      for (final entry in _values.entries) {
        String? staged;
        for (var attempt = 0; attempt < 5; attempt++) {
          final slot =
              'credential_${_random(16).map((n) => n.toRadixString(16).padLeft(2, '0')).join()}';
          if (vault is NewCredentialVault) {
            try {
              await (vault as NewCredentialVault).writeNew(slot, entry.value);
            } on CredentialSlotExists {
              continue;
            }
            owned.add(slot);
          } else {
            if (await vault.read(slot) != null) continue;
            owned.add(slot);
            await vault.write(slot, entry.value);
          }
          staged = slot;
          break;
        }
        if (staged == null) throw StateError('无法分配安全密钥存储，请重新验证备份');
        slots[entry.key] = staged;
      }
      return Map.unmodifiable(slots);
    } catch (_) {
      for (final slot in owned) {
        try {
          await vault.delete(slot);
        } catch (_) {}
      }
      rethrow;
    }
  }

  void discard() {
    _values.clear();
    _discarded = true;
  }
}

Future<RestoredBackupCredentials> openBackupCredentials(
  Uint8List bytes,
  String password,
  String databaseSha256,
  Set<String> profileIds,
) async {
  validateBackupPassword(password);
  validateBackupCredentialProfiles(profileIds);
  if (!_digest.hasMatch(databaseSha256) ||
      bytes.length < 28 ||
      bytes.length > backupCredentialsMaxSealedBytes ||
      ascii.decode(bytes.sublist(0, 8), allowInvalid: true) != _magic) {
    throw const FormatException('备份密钥封装无效');
  }
  final size = ByteData.sublistView(bytes, 8, 12).getUint32(0, Endian.little);
  if (size < 2 || size > 4096 || 12 + size + 16 > bytes.length) {
    throw const FormatException('备份密钥封装头损坏');
  }
  final value = jsonDecode(utf8.decode(bytes.sublist(12, 12 + size)));
  if (value is! Map ||
      value['format'] != 'bandu-credentials' ||
      value['version'] != 1 ||
      value['cipher'] != 'AES-256-GCM' ||
      value['kdf'] != 'PBKDF2-HMAC-SHA256' ||
      value['iterations'] != backupEnvelopeIterations ||
      value['databaseSha256'] != databaseSha256 ||
      value['plainBytes'] is! int ||
      (value['plainBytes'] as int) < 2 ||
      (value['plainBytes'] as int) > _maxPlainBytes ||
      value['profiles'] is! int ||
      (value['profiles'] as int) < 0 ||
      (value['profiles'] as int) > 1000 ||
      value['salt'] is! String ||
      value['nonce'] is! String) {
    throw const FormatException('备份密钥参数或书库关联无效');
  }
  if (bytes.length != 12 + size + (value['plainBytes'] as int) + 16) {
    throw const FormatException('备份密钥封装长度无效');
  }
  final salt = base64Decode(value['salt'] as String),
      nonce = base64Decode(value['nonce'] as String);
  if (salt.length != 16 || nonce.length != 12) {
    throw const FormatException('备份密钥封装参数损坏');
  }
  late List<int> plain;
  try {
    plain = await AesGcm.with256bits().decrypt(
      SecretBox(
        bytes.sublist(12 + size, bytes.length - 16),
        nonce: nonce,
        mac: Mac(bytes.sublist(bytes.length - 16)),
      ),
      secretKey: await _key(password, salt),
      aad: bytes.sublist(0, 12 + size),
    );
  } on SecretBoxAuthenticationError {
    throw const FormatException('备份密码不正确或密钥资料已损坏');
  }
  try {
    final decoded = jsonDecode(utf8.decode(plain));
    if (decoded is! Map || decoded.length != value['profiles']) {
      throw const FormatException('备份密钥数量无效');
    }
    final values = <String, String>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String ||
          entry.value is! String ||
          !profileIds.contains(entry.key)) {
        throw const FormatException('备份密钥与接口配置不匹配');
      }
      values[entry.key as String] = entry.value as String;
    }
    _validateValues(values);
    return RestoredBackupCredentials._(values);
  } finally {
    if (plain is Uint8List) plain.fillRange(0, plain.length, 0);
  }
}
