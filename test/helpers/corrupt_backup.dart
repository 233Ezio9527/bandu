import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

/// Corrupt only a synthetic backup's database while keeping its archive framing
/// and per-entry digest valid, so restore tests reach structural validation.
Future<File> corruptBackupDatabase(
  File validBackup,
  Directory workspace,
  void Function(Database) mutate,
) async {
  await workspace.create(recursive: true);
  final bytes = await validBackup.readAsBytes();
  if (ascii.decode(bytes.sublist(0, 8)) != 'BANDU01\n') {
    throw StateError('Expected an unencrypted synthetic backup');
  }
  final output = BytesBuilder(copy: false)..add(bytes.sublist(0, 8));
  var cursor = 8;
  Map<String, dynamic> readHeader() {
    final length = ByteData.sublistView(
      bytes,
      cursor,
      cursor + 4,
    ).getUint32(0, Endian.little);
    cursor += 4;
    final header = jsonDecode(
      utf8.decode(bytes.sublist(cursor, cursor + length)),
    ) as Map<String, dynamic>;
    cursor += length;
    return header;
  }

  void writeHeader(Map<String, dynamic> header) {
    final encoded = utf8.encode(jsonEncode(header));
    final size = ByteData(4)..setUint32(0, encoded.length, Endian.little);
    output.add(size.buffer.asUint8List());
    output.add(encoded);
  }

  writeHeader(readHeader());
  var changed = false;
  while (true) {
    final entry = readHeader();
    if (entry.containsKey('end')) {
      if (!changed || cursor != bytes.length) {
        throw StateError('Synthetic backup database or end marker missing');
      }
      writeHeader(entry);
      break;
    }
    final length = entry['length'] as int;
    var body = bytes.sublist(cursor, cursor + length);
    cursor += length;
    if (entry['name'] == 'reader.sqlite') {
      if (changed) throw StateError('Duplicate synthetic backup database');
      final file = File('${workspace.path}/mutated.sqlite');
      await file.writeAsBytes(body, flush: true);
      final database = sqlite3.open(file.path);
      try {
        database.execute('PRAGMA journal_mode=DELETE');
        mutate(database);
      } finally {
        database.close();
      }
      body = await file.readAsBytes();
      entry['length'] = body.length;
      entry['sha256'] = sha256.convert(body).toString();
      changed = true;
    }
    writeHeader(entry);
    output.add(body);
  }
  return File('${workspace.path}/corrupt.bandu')
      .writeAsBytes(output.takeBytes(), flush: true);
}
