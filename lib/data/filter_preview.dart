import 'dart:async';
import 'dart:isolate';

import 'package:drift/drift.dart';

import '../core/text_filter_policy.dart';
import '../core/text_blocks.dart';
import 'reader_store.dart';

class FilterPreviewExample {
  const FilterPreviewExample(this.rule, this.source, this.permitted);
  final int rule;
  final SourceSelection source;
  final bool permitted;
}

class FilterPreviewResult {
  const FilterPreviewResult(this.counts, this.examples, this.units);
  final List<int> counts;
  final List<FilterPreviewExample> examples;
  final int units;
}

class FilterPreviewJob {
  bool _cancelled = false;
  _FilterWorker? _worker;
  void cancel() {
    _cancelled = true;
    _worker?.close();
  }

  Future<FilterPreviewResult> run(
    ReaderStore store,
    int bookId,
    List<TextFilterRule> rules, {
    required Future<bool> Function(SourceSelection) permitted,
    bool Function()? cancelled,
    void Function(int, int)? onProgress,
  }) async {
    final policy = TextFilterPolicy(rules);
    bool stopped() => _cancelled || cancelled?.call() == true;
    final book = await store
        .customSelect(
          "SELECT units,blocks,path,state FROM books WHERE id=? AND kind IN ('text','pdf')",
          variables: [Variable(bookId)],
        )
        .getSingleOrNull();
    if (book == null || book.read<String>('state') != 'ready') {
      throw StateError('书籍未就绪');
    }
    final units = book.read<int>('units'), blocks = book.read<int>('blocks');
    if (!policy.active) {
      return FilterPreviewResult(List.filled(rules.length, 0), const [], units);
    }
    final worker = _worker = _FilterWorker();
    try {
      await worker.start();
      await worker.request(['begin', rules.map((r) => r.toJson()).toList()]);
      var ordinal = 0, cursor = 0;
      var progressAt = DateTime.now();
      while (ordinal < blocks) {
        if (stopped()) {
          throw StateError('过滤预览已暂停');
        }
        final rows = await store
            .customSelect(
              'SELECT ordinal,start,body FROM blocks WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT 8',
              variables: [Variable(bookId), Variable(ordinal)],
            )
            .get();
        if (rows.isEmpty) {
          throw StateError('原文块缺失');
        }
        await worker.request([
          'batch',
          [
            for (final r in rows)
              [r.read<int>('start'), r.read<String>('body')],
          ],
        ]);
        ordinal = rows.last.read<int>('ordinal') + 1;
        cursor =
            rows.last.read<int>('start') +
            rows.last.read<String>('body').length;
        if (DateTime.now().difference(progressAt).inMilliseconds >= 100) {
          onProgress?.call(cursor, units);
          progressAt = DateTime.now();
        }
      }
      if (cursor != units || stopped()) {
        throw StateError('原文变化或预览已暂停');
      }
      final raw = await worker.request(['finish']) as Map;
      final counts = (raw['counts'] as List).cast<int>(),
          examples = <FilterPreviewExample>[];
      for (final item in raw['examples'] as List) {
        if (stopped()) {
          throw StateError('过滤预览已暂停');
        }
        final r = item as Map;
        final source = await store.selection(
          bookId,
          r['start'] as int,
          r['end'] as int,
        );
        examples.add(
          FilterPreviewExample(
            r['rule'] as int,
            source,
            await permitted(source),
          ),
        );
      }
      final latest = await store
          .customSelect(
            'SELECT units,blocks,path FROM books WHERE id=?',
            variables: [Variable(bookId)],
          )
          .getSingleOrNull();
      if (stopped() ||
          latest == null ||
          latest.read<int>('units') != units ||
          latest.read<int>('blocks') != blocks ||
          latest.read<String>('path') != book.read<String>('path')) {
        throw StateError('原文变化或预览已暂停，请重新预览');
      }
      onProgress?.call(units, units);
      return FilterPreviewResult(counts, examples, units);
    } finally {
      worker.close();
      _worker = null;
    }
  }
}

void _filterWorkerMain(SendPort output) {
  final input = ReceivePort();
  output.send(input.sendPort);
  TextFilterCounter? counter;
  input.listen((dynamic raw) {
    try {
      final message = raw as List;
      switch (message[0]) {
        case 'begin':
          counter = TextFilterCounter([
            for (final r in message[1] as List)
              TextFilterRule.fromJson(r as Map),
          ]);
          output.send(null);
        case 'batch':
          for (final row in message[1] as List) {
            counter!.add(row[0] as int, row[1] as String);
          }
          output.send(null);
        case 'finish':
          final value = counter!.finish();
          output.send({
            'counts': value.counts,
            'examples': value.examples.map((e) => e.toJson()).toList(),
          });
        default:
          throw StateError('未知过滤操作');
      }
    } catch (_) {
      output.send({'error': '过滤预览失败，未更改规则或原文'});
    }
  });
}

class _FilterWorker {
  _FilterWorker() {
    _ready.future.ignore();
  }
  final _ready = Completer<SendPort>();
  final _messages = ReceivePort(), _errors = ReceivePort();
  Completer<dynamic>? _pending;
  Isolate? _isolate;
  bool _closed = false;
  Future<void> start() async {
    _messages.listen((dynamic message) {
      if (message is SendPort) {
        if (!_ready.isCompleted) {
          _ready.complete(message);
        }
        return;
      }
      final pending = _pending;
      if (pending == null || pending.isCompleted) {
        return;
      }
      if (message is Map && message.containsKey('error')) {
        pending.completeError(StateError(message['error'] as String));
      } else {
        pending.complete(message);
      }
    });
    _errors.listen((_) => close());
    _isolate = await Isolate.spawn(
      _filterWorkerMain,
      _messages.sendPort,
      onError: _errors.sendPort,
    );
    if (_closed) {
      _isolate!.kill(priority: Isolate.immediate);
      throw StateError('过滤预览已暂停');
    }
    await _ready.future.timeout(const Duration(seconds: 10));
  }

  Future<dynamic> request(List<Object> message) async {
    if (_closed) {
      throw StateError('过滤预览已暂停');
    }
    if (_pending != null) {
      throw StateError('过滤预览请求重叠');
    }
    final port = await _ready.future;
    if (_closed) {
      throw StateError('过滤预览已暂停');
    }
    final response = _pending = Completer<dynamic>();
    port.send(message);
    try {
      return await response.future.timeout(const Duration(seconds: 30));
    } finally {
      _pending = null;
    }
  }

  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    final error = StateError('过滤预览已暂停');
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    }
    if (_pending != null && !_pending!.isCompleted) {
      _pending!.completeError(error);
    }
    _isolate?.kill(priority: Isolate.immediate);
    _messages.close();
    _errors.close();
  }
}
