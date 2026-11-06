import 'dart:convert';
import 'dart:io';

import 'package:enough_convert/gbk.dart';

enum TextEncoding {
  utf8('UTF-8'),
  utf16le('UTF-16 LE'),
  utf16be('UTF-16 BE'),
  gbk('GBK / GB2312');

  const TextEncoding(this.label);
  final String label;
}

class TextEncodingPreview {
  const TextEncodingPreview(this.encoding, this.text, this.bytes, this.reason);
  final TextEncoding encoding;
  final String text, reason;
  final int bytes;
}

/// Probe at most 64 KiB; a truncated multibyte tail is not a decoding error.
Future<TextEncodingPreview> previewTextEncoding(
  File file, {
  TextEncoding? encoding,
}) async {
  final handle = await file.open();
  late List<int> bytes;
  late int size;
  try {
    size = await handle.length();
    bytes = await handle.read(65536);
  } finally {
    await handle.close();
  }
  final complete = bytes.length == size;
  var reason = '手动选择；预览仅检查文件开头，导入时会校验全部文本。';
  if (encoding == null) {
    if (bytes.length >= 4 &&
        (bytes[0] == 0xff &&
                bytes[1] == 0xfe &&
                bytes[2] == 0 &&
                bytes[3] == 0 ||
            bytes[0] == 0 &&
                bytes[1] == 0 &&
                bytes[2] == 0xfe &&
                bytes[3] == 0xff)) {
      throw const FormatException('暂不支持 UTF-32，请先转换为 UTF-8。');
    }
    if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xfe) {
      encoding = TextEncoding.utf16le;
      reason = '根据 UTF-16 LE 字节序标记识别。';
    } else if (bytes.length >= 2 && bytes[0] == 0xfe && bytes[1] == 0xff) {
      encoding = TextEncoding.utf16be;
      reason = '根据 UTF-16 BE 字节序标记识别。';
    } else {
      try {
        _decodePreview(bytes, TextEncoding.utf8, complete);
        encoding = TextEncoding.utf8;
        reason = '开头符合 UTF-8；无标记文本仍需确认预览。';
      } on FormatException {
        encoding = TextEncoding.gbk;
        reason = '开头不符合 UTF-8，尝试 GBK；请确认预览，识别不保证正确。';
      }
    }
  }
  var text = _decodePreview(bytes, encoding, complete);
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  if (text.contains('\u0000')) {
    throw const FormatException('文本含空字符，可能是无标记 UTF-16 或二进制文件，请手动选择正确编码。');
  }
  // Keep a full surrogate pair at the preview boundary.
  var end = text.length.clamp(0, 4096);
  if (end < text.length &&
      end > 0 &&
      text.codeUnitAt(end - 1) >= 0xd800 &&
      text.codeUnitAt(end - 1) <= 0xdbff) {
    end--;
  }
  return TextEncodingPreview(encoding, text.substring(0, end), size, reason);
}

String _decodePreview(List<int> bytes, TextEncoding encoding, bool complete) {
  final result = StringBuffer();
  final sink = decoderFor(encoding)
      .startChunkedConversion(StringConversionSink.fromStringSink(result));
  sink.add(bytes);
  if (complete) sink.close();
  return result.toString();
}

Converter<List<int>, String> decoderFor(TextEncoding encoding) =>
    switch (encoding) {
      TextEncoding.utf8 => const Utf8Decoder(),
      TextEncoding.gbk => const GbkDecoder(),
      TextEncoding.utf16le => const _Utf16Decoder(true),
      TextEncoding.utf16be => const _Utf16Decoder(false),
    };

class _Utf16Decoder extends Converter<List<int>, String> {
  const _Utf16Decoder(this.littleEndian);
  final bool littleEndian;
  @override
  String convert(List<int> input) {
    final text = StringBuffer();
    startChunkedConversion(StringConversionSink.fromStringSink(text))
      ..add(input)
      ..close();
    return text.toString();
  }

  @override
  Sink<List<int>> startChunkedConversion(Sink<String> sink) =>
      _Utf16Sink(sink, littleEndian);
}

class _Utf16Sink implements Sink<List<int>> {
  _Utf16Sink(this.sink, this.littleEndian);
  final Sink<String> sink;
  final bool littleEndian;
  int? _byte, _high;
  bool _closed = false;
  @override
  void add(List<int> data) {
    if (_closed) throw StateError('Decoder is closed');
    final units = <int>[];
    for (final b in data) {
      if (b < 0 || b > 255) throw const FormatException('Invalid byte');
      if (_byte == null) {
        _byte = b;
        continue;
      }
      final unit = littleEndian ? _byte! | b << 8 : _byte! << 8 | b;
      _byte = null;
      if (_high != null) {
        if (unit < 0xdc00 || unit > 0xdfff) {
          throw const FormatException('UTF-16 surrogate pair is incomplete');
        }
        units.addAll([_high!, unit]);
        _high = null;
      } else if (unit >= 0xd800 && unit <= 0xdbff) {
        _high = unit;
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        throw const FormatException('Unexpected UTF-16 low surrogate');
      } else {
        units.add(unit);
      }
    }
    if (units.isNotEmpty) sink.add(String.fromCharCodes(units));
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (_byte != null || _high != null) {
      throw const FormatException('UTF-16 ending is incomplete');
    }
    sink.close();
  }
}
