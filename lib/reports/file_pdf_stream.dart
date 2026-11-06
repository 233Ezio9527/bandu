import 'dart:io';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';

/// Seekable, buffered output. The PDF package can patch cross references
/// without allocating a second byte array containing the complete document.
class FilePdfStream extends PdfStream {
  FilePdfStream._(this._file, this.cancelled);
  factory FilePdfStream.create(File destination, {bool Function()? cancelled}) {
    destination.createSync(exclusive: true);
    return FilePdfStream._(
      destination.openSync(mode: FileMode.writeOnly),
      cancelled,
    );
  }
  final RandomAccessFile _file;
  final bool Function()? cancelled;
  final _buffer = Uint8List(65536);
  int _committed = 0, _used = 0;
  bool _closed = false;
  void _check() {
    if (_closed) throw StateError('PDF 输出已关闭');
    if (cancelled?.call() == true) throw StateError('PDF 导出已取消');
  }

  @override
  int get offset => _committed + _used;
  void flush() {
    _check();
    if (_used > 0) {
      _file.writeFromSync(_buffer, 0, _used);
      _committed += _used;
      _used = 0;
    }
  }

  @override
  void putByte(int s) {
    _check();
    if (_used == _buffer.length) flush();
    _buffer[_used++] = s;
  }

  @override
  void putBytes(List<int> s) {
    final bytes = s;
    _check();
    if (bytes.length <= _buffer.length - _used) {
      _buffer.setRange(_used, _used + bytes.length, bytes);
      _used += bytes.length;
      return;
    }
    flush();
    if (bytes.length >= _buffer.length) {
      _file.writeFromSync(bytes);
      _committed += bytes.length;
    } else {
      _buffer.setRange(0, bytes.length, bytes);
      _used = bytes.length;
    }
  }

  @override
  void setBytes(int offset, Iterable<int> iterable) {
    _check();
    final at = offset;
    final bytes = iterable is List<int>
        ? iterable
        : iterable.toList(growable: false);
    if (at < 0 || at + bytes.length > this.offset) {
      throw RangeError('PDF 修补范围越界');
    }
    flush();
    _file.setPositionSync(at);
    _file.writeFromSync(bytes);
    _file.setPositionSync(_committed);
  }

  @override
  void putStream(PdfStream s) => putBytes(s.output());
  @override
  Uint8List output() => throw UnsupportedError('PDF 使用文件输出，禁止整份加载到内存');
  void close() {
    if (_closed) return;
    try {
      flush();
      _file.flushSync();
    } finally {
      _closed = true;
      _file.closeSync();
    }
  }
}
