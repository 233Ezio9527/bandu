import 'dart:io';
import 'dart:typed_data';

import 'package:bandu_reader/reports/file_pdf_stream.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('file stream flushes bounded chunks and random patches preserve offsets and existing files', () async {
    final root = await Directory.systemTemp.createTemp('bandu-pdf-stream-');
    try {
      final destination = File('${root.path}/output.bin');
      final bytes = Uint8List.fromList(List.generate(200000, (i) => i % 251));
      final sink = FilePdfStream.create(destination);
      sink.putString('header-');
      sink.putBytes(bytes.sublist(0, 60000));
      sink.putBytes(bytes.sublist(60000));
      sink.putByte(33);
      final end = sink.offset;
      expect(end, 200008);
      sink.setBytes(3, [88, 89, 90]);
      expect(sink.offset, end);
      expect(() => sink.setBytes(end, [1]), throwsRangeError);
      expect(() => sink.output(), throwsUnsupportedError);
      sink.close();
      sink.close();
      expect(() => sink.putByte(1), throwsStateError);
      final result = await destination.readAsBytes();
      expect(result.length, end);
      expect(String.fromCharCodes(result.take(7)), 'heaXYZ-');
      expect(result.sublist(7, result.length - 1), bytes);
      expect(result.last, 33);
      expect(
        () => FilePdfStream.create(destination),
        throwsA(isA<FileSystemException>()),
      );
      expect(await destination.length(), end);
    } finally {
      await root.delete(recursive: true);
    }
  });
}
