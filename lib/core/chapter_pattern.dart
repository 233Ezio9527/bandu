import 'dart:async';
import 'dart:isolate';

import 'package:characters/characters.dart';

import 'ingest_worker.dart' show ImportCancelled;

const defaultChapterPattern =
    r'^(?:第[零〇一二三四五六七八九十百千万两0-9]+[章节回卷部篇].{0,80}|Chapter\s+\d+[^\r\n]{0,80}|#{1,6}\s+[^\r\n]{1,120})$';

class ChapterRulePreferences {
  const ChapterRulePreferences({
    this.pattern = defaultChapterPattern,
    this.caseSensitive = false,
    this.examples = const [],
    this.segmentUnits = 3000,
  });
  final String pattern;
  final bool caseSensitive;
  final List<String> examples;
  final int segmentUnits;
  void validate() {
    if (segmentUnits < 1000 ||
        segmentUnits > 50000 ||
        pattern.isEmpty ||
        pattern.length > 512 ||
        examples.length > 20 ||
        examples.any(
          (s) =>
              s.trim().isEmpty ||
              s.length > 120 ||
              s.contains('\n') ||
              s.contains('\r'),
        )) {
      throw ArgumentError(
        '正则最多 512 字符，标题示例最多 20 个单行文本，每个最多 120 字符；自动分段长度为 1000–50000 个原文单元',
      );
    }
  }

  Map<String, Object> toJson() => {
    'pattern': pattern,
    'caseSensitive': caseSensitive,
    'examples': examples,
    'segmentUnits': segmentUnits,
  };
  factory ChapterRulePreferences.fromJson(Map<dynamic, dynamic> map) {
    final result = ChapterRulePreferences(
      pattern: map['pattern'] as String? ?? defaultChapterPattern,
      caseSensitive: map['caseSensitive'] as bool? ?? false,
      examples: (map['examples'] as List? ?? []).cast<String>(),
      segmentUnits: map['segmentUnits'] as int? ?? 3000,
    );
    result.validate();
    return result;
  }
}

String inferChapterPattern(List<String> input) {
  final samples = input
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList();
  if (samples.length < 2 ||
      samples.length > 20 ||
      samples.any((s) => s.length > 120 || s.contains('\n'))) {
    throw ArgumentError('请提供 2–20 个不同的单行标题，每个最多 120 字符');
  }
  final chinese = RegExp(r'^第[零〇一二三四五六七八九十百千万两0-9]+[章节回卷部篇]');
  if (samples.every(chinese.hasMatch)) {
    return r'^第[零〇一二三四五六七八九十百千万两0-9]+[章节回卷部篇][^\r\n]{0,80}$';
  }
  if (samples.every(
    RegExp(r'^Chapter[ \t]+[0-9]+', caseSensitive: false).hasMatch,
  )) {
    return r'^Chapter[ \t]+[0-9]+[^\r\n]{0,80}$';
  }
  if (samples.every(RegExp(r'^#{1,6}[ \t]+').hasMatch)) {
    return r'^#{1,6}[ \t]+[^\r\n]{1,120}$';
  }
  var prefix = samples.first;
  for (final s in samples.skip(1)) {
    var length = 0;
    while (length < prefix.length &&
        length < s.length &&
        prefix.codeUnitAt(length) == s.codeUnitAt(length)) {
      length++;
    }
    prefix = prefix.substring(0, length);
  }
  prefix = prefix.replaceFirst(RegExp(r'[零〇一二三四五六七八九十百千万两0-9]+$'), '');
  if (prefix.isNotEmpty &&
      prefix.codeUnitAt(prefix.length - 1) >= 0xd800 &&
      prefix.codeUnitAt(prefix.length - 1) <= 0xdbff) {
    prefix = prefix.substring(0, prefix.length - 1);
  }
  if (prefix.trim().isEmpty) throw StateError('这些示例没有稳定的共同前缀，请补充示例或手动输入正则');
  return '^${RegExp.escape(prefix)}[^\\r\\n]{1,120}\$';
}

/// Assemble bounded lines even when chapter headings cross storage blocks.
class ChapterLines {
  String _pending = '';
  int _start = 0, _expected = 0;
  bool _long = false;
  List<List<Object>> add(int start, String text) {
    if (start != _expected) throw StateError('原文块不连续');
    _expected = start + text.length;
    final rows = <List<Object>>[];
    var cursor = 0;
    while (cursor < text.length) {
      final nl = text.indexOf('\n', cursor);
      final end = nl < 0 ? text.length : nl;
      if (!_long) {
        if (_pending.length + end - cursor > 512) {
          _long = true;
          _pending = '';
        } else {
          _pending += text.substring(cursor, end);
        }
      }
      if (nl < 0) break;
      if (!_long && _pending.trim().isNotEmpty) {
        rows.add([_start, _pending.trim()]);
      }
      _pending = '';
      _long = false;
      _start = start + nl + 1;
      cursor = nl + 1;
    }
    return rows;
  }

  List<List<Object>> finish() => _long || _pending.trim().isEmpty
      ? []
      : [
          [_start, _pending.trim()],
        ];
}

/// Arbitrary user regex never executes on the UI or database isolate.
class ChapterPatternWorker {
  ChapterPatternWorker() {
    _ready.future.ignore();
  }
  final _port = ReceivePort(), _errors = ReceivePort();
  final _ready = Completer<void>();
  Isolate? _isolate;
  SendPort? _commands;
  StreamSubscription<dynamic>? _sub, _errorSub;
  Completer<List<List<Object>>>? _pending;
  bool _closed = false;
  Future<void> start(String pattern, {bool caseSensitive = false}) async {
    if (pattern.isEmpty || pattern.length > 512) {
      throw ArgumentError('正则须为 1–512 字符');
    }
    _ready.future.ignore();
    _sub = _port.listen((dynamic message) {
      if (_closed) return;
      if (message is SendPort) {
        _commands = message;
        if (!_ready.isCompleted) _ready.complete();
        return;
      }
      if (message is Map && message['error'] is String) {
        final error = FormatException(message['error'] as String);
        if (!_ready.isCompleted) _ready.completeError(error);
        _pending?.completeError(error);
      } else if (message is List) {
        _pending?.complete([
          for (final row in message) List<Object>.from(row as List),
        ]);
      }
    });
    _errorSub = _errors.listen((dynamic error) {
      final failure = StateError('章节正则工作进程异常');
      if (!_ready.isCompleted) _ready.completeError(failure);
      if (_pending?.isCompleted == false) _pending!.completeError(failure);
    });
    _isolate = await Isolate.spawn(
      _chapterWorker,
      [_port.sendPort, pattern, caseSensitive],
      onError: _errors.sendPort,
      errorsAreFatal: true,
    );
    if (_closed) {
      _isolate?.kill(priority: Isolate.immediate);
      throw ImportCancelled();
    }
    try {
      await _ready.future.timeout(const Duration(seconds: 10));
    } catch (_) {
      close();
      rethrow;
    }
  }

  Future<List<List<Object>>> match(List<List<Object>> lines) async {
    if (_closed) throw ImportCancelled();
    if (_pending != null) throw StateError('正则批次重叠');
    final pending = Completer<List<List<Object>>>();
    _pending = pending;
    _commands!.send(lines);
    try {
      return await pending.future.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      close();
      throw const FormatException('正则匹配超过单批 2 秒，已停止；请简化表达式');
    } finally {
      _pending = null;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _isolate?.kill(priority: Isolate.immediate);
    if (!_ready.isCompleted) _ready.completeError(ImportCancelled());
    if (_pending?.isCompleted == false) {
      _pending!.completeError(ImportCancelled());
    }
    unawaited(_sub?.cancel());
    unawaited(_errorSub?.cancel());
    _port.close();
    _errors.close();
  }
}

void _chapterWorker(List<Object> args) {
  final parent = args[0] as SendPort;
  late RegExp regex;
  try {
    regex = RegExp(
      args[1] as String,
      caseSensitive: args[2] as bool,
      unicode: true,
    );
  } catch (_) {
    parent.send({'error': '正则表达式语法无效'});
    return;
  }
  final input = ReceivePort();
  parent.send(input.sendPort);
  input.listen((dynamic message) {
    try {
      final found = <List<Object>>[];
      for (final item in message as List) {
        final line = item as List, text = line[1] as String;
        if (text.length > 512) throw const FormatException('标题行超过上限');
        final match = regex.firstMatch(text);
        if (match != null && match.start == 0 && match.end == text.length) {
          var title = text;
          if (title.length > 120) {
            final out = StringBuffer();
            for (final c in title.characters) {
              if (out.length + c.length > 119) break;
              out.write(c);
            }
            title = '$out…';
          }
          found.add([line[0] as int, title]);
        }
      }
      parent.send(found);
    } catch (_) {
      parent.send({'error': '正则批次处理失败，请检查表达式'});
    }
  });
}
