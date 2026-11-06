import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

const backupEnvelopeMagic = 'BANDUE1\n';
const backupEnvelopeChunkBytes = 65536;
const backupEnvelopeIterations = 600000;
const _maxPlainBytes = 65536 * 0xfffffffe;

void validateBackupPassword(String password) {
  if (password.runes.length < 8 ||
      password.length > 1024 ||
      password.trim().isEmpty) {
    throw const FormatException('备份密码需要 8–1024 个字符');
  }
}

Future<bool> isEncryptedBackup(File file) async {
  final handle = await file.open();
  try {
    return ascii.decode(await handle.read(8), allowInvalid: true) ==
        backupEnvelopeMagic;
  } finally {
    await handle.close();
  }
}

Future<File> encryptBackupEnvelope(File input, File output, String password) {
  validateBackupPassword(password);
  final source = input.path, destination = output.path;
  return Isolate.run(() => _encrypt(source, destination, password));
}

Future<File> decryptBackupEnvelope(File input, File output, String password) {
  validateBackupPassword(password);
  final source = input.path, destination = output.path;
  return Isolate.run(() => _decrypt(source, destination, password));
}

Uint8List _u32(int n) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, n, Endian.little);
Uint8List _randomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

Uint8List _nonce(List<int> prefix, int index) =>
    Uint8List.fromList([...prefix, ..._u32(index)]);
Uint8List _aad(List<int> header, int index, int length) =>
    Uint8List.fromList([...header, ..._u32(index), ..._u32(length)]);
Future<Uint8List> _exact(RandomAccessFile file, int length) async {
  final result = Uint8List(length);
  var offset = 0;
  while (offset < length) {
    final read = await file.readInto(result, offset, length);
    if (read == 0) throw const FormatException('备份文件不完整');
    offset += read;
  }
  return result;
}

Future<SecretKey> _key(String password, List<int> salt) => Pbkdf2(
  macAlgorithm: Hmac.sha256(),
  iterations: backupEnvelopeIterations,
  bits: 256,
).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);
Future<FileStat> _regular(String path) async {
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('备份来源不是普通文件');
  }
  return File(path).stat();
}

Future<void> _unchanged(String path, FileStat before) async {
  final after = await _regular(path);
  if (after.size != before.size || after.modified != before.modified) {
    throw const FormatException('处理期间备份来源发生变化');
  }
}

Future<File> _encrypt(
  String source,
  String destination,
  String password,
) async {
  final stat = await _regular(source);
  if (stat.size < 8 || stat.size > _maxPlainBytes) {
    throw const FormatException('备份文件长度不支持');
  }
  final salt = _randomBytes(16), prefix = _randomBytes(8);
  final metadata = utf8.encode(
    jsonEncode({
      'v': 1,
      'cipher': 'AES-256-GCM',
      'kdf': 'PBKDF2-HMAC-SHA256',
      'iterations': backupEnvelopeIterations,
      'chunkBytes': backupEnvelopeChunkBytes,
      'plainBytes': stat.size,
      'salt': base64Encode(salt),
      'noncePrefix': base64Encode(prefix),
    }),
  );
  final header = Uint8List.fromList([
    ...ascii.encode(backupEnvelopeMagic),
    ..._u32(metadata.length),
    ...metadata,
  ]);
  final key = await _key(password, salt), cipher = AesGcm.with256bits();
  final input = await File(source).open();
  RandomAccessFile? output;
  var owned = false, complete = false;
  final file = File(destination);
  try {
    await file.create(exclusive: true);
    owned = true;
    output = await file.open(mode: FileMode.writeOnly);
    await output.writeFrom(header);
    var remaining = stat.size, index = 0;
    while (true) {
      final length = min(remaining, backupEnvelopeChunkBytes),
          plain = await _exact(input, length);
      final box = await cipher.encrypt(
        plain,
        secretKey: key,
        nonce: _nonce(prefix, index),
        aad: _aad(header, index, length),
      );
      await output.writeFrom(_u32(length));
      await output.writeFrom(box.cipherText);
      await output.writeFrom(box.mac.bytes);
      plain.fillRange(0, plain.length, 0);
      if (length == 0) break;
      remaining -= length;
      index++;
    }
    if ((await input.read(1)).isNotEmpty) {
      throw const FormatException('处理期间备份来源发生变化');
    }
    await _unchanged(source, stat);
    await output.flush();
    complete = true;
    return file;
  } finally {
    await input.close();
    await output?.close();
    if (owned && !complete && await file.exists()) await file.delete();
  }
}

Future<File> _decrypt(
  String source,
  String destination,
  String password,
) async {
  final stat = await _regular(source), input = await File(source).open();
  RandomAccessFile? output;
  var owned = false, complete = false;
  final file = File(destination);
  try {
    final magic = await _exact(input, 8);
    if (ascii.decode(magic, allowInvalid: true) != backupEnvelopeMagic) {
      throw const FormatException('不是密码备份');
    }
    final sizeBytes = await _exact(input, 4),
        size = ByteData.sublistView(sizeBytes).getUint32(0, Endian.little);
    if (size < 2 || size > 4096) throw const FormatException('密码备份头损坏');
    final raw = await _exact(input, size);
    final value = jsonDecode(utf8.decode(raw));
    if (value is! Map ||
        value['v'] != 1 ||
        value['cipher'] != 'AES-256-GCM' ||
        value['kdf'] != 'PBKDF2-HMAC-SHA256' ||
        value['iterations'] != backupEnvelopeIterations ||
        value['chunkBytes'] != backupEnvelopeChunkBytes ||
        value['plainBytes'] is! int ||
        (value['plainBytes'] as int) < 8 ||
        (value['plainBytes'] as int) > _maxPlainBytes ||
        value['salt'] is! String ||
        value['noncePrefix'] is! String) {
      throw const FormatException('密码备份版本或参数不支持');
    }
    final salt = base64Decode(value['salt'] as String),
        prefix = base64Decode(value['noncePrefix'] as String);
    if (salt.length != 16 || prefix.length != 8) {
      throw const FormatException('密码备份参数损坏');
    }
    final header = Uint8List.fromList([...magic, ...sizeBytes, ...raw]);
    var remaining = value['plainBytes'] as int, index = 0;
    final expectedChunks =
        (remaining + backupEnvelopeChunkBytes - 1) ~/ backupEnvelopeChunkBytes;
    if (stat.size != header.length + remaining + (expectedChunks + 1) * 20) {
      throw const FormatException('密码备份长度不完整');
    }
    final key = await _key(password, salt), cipher = AesGcm.with256bits();
    await file.create(exclusive: true);
    owned = true;
    output = await file.open(mode: FileMode.writeOnly);
    while (true) {
      final lengthBytes = await _exact(input, 4),
          length = ByteData.sublistView(lengthBytes)
              .getUint32(0, Endian.little);
      if (length != min(remaining, backupEnvelopeChunkBytes)) {
        throw const FormatException('密码备份分块顺序损坏');
      }
      final encrypted = await _exact(input, length),
          mac = await _exact(input, 16);
      late List<int> plain;
      try {
        plain = await cipher.decrypt(
          SecretBox(encrypted, nonce: _nonce(prefix, index), mac: Mac(mac)),
          secretKey: key,
          aad: _aad(header, index, length),
        );
      } on SecretBoxAuthenticationError {
        throw const FormatException('密码不正确或备份已损坏');
      }
      await output.writeFrom(plain);
      plain.fillRange(0, plain.length, 0);
      if (length == 0) break;
      remaining -= length;
      index++;
    }
    if ((await input.read(1)).isNotEmpty) {
      throw const FormatException('密码备份尾部损坏');
    }
    await _unchanged(source, stat);
    await output.flush();
    complete = true;
    return file;
  } finally {
    await input.close();
    await output?.close();
    if (owned && !complete && await file.exists()) await file.delete();
  }
}
