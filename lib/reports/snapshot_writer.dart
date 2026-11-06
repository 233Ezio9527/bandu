import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'pdf_export.dart';

/// Pure-Dart writer, also exercised with independent PDF text/render checks.
Future<File> writeReportSnapshot(
  File snapshot,
  File destination, {
  required bool pdf,
  Uint8List? font,
  bool Function()? cancelled,
}) async {
  final reader = snapshot.openSync();
  final first = _lines(reader).iterator;
  var ownsMarkdown = false;
  try {
    if (!first.moveNext()) throw const FormatException('报告快照为空');
    final meta = jsonDecode(first.current) as Map;
    Iterable<ReportPdfSection> sections() sync* {
      if (cancelled?.call() == true) throw StateError('报告导出已取消');
      yield ReportPdfSection(
        '资料范围与说明',
        '关注方向：${meta['focus'] ?? ''}\n${meta['coverage']}\n${meta['status'] == 'complete' ? '报告已完成。' : '这是一份尚未完成的阶段报告。'}\n${meta['selectionDescription'] ?? (meta['details'] == true ? '包含总报告及已完成分节。' : '本文件仅含总报告；完整原文出处可在伴读书库的分节分析中核对。')}',
      );
      while (first.moveNext()) {
        if (cancelled?.call() == true) throw StateError('报告导出已取消');
        final node = jsonDecode(first.current) as Map;
        final refs = (node['references'] as List).cast<String>();
        yield ReportPdfSection(
          '分节 #${node['node']} · 概览',
          node['brief'] as String,
          references: refs,
          inferred: true,
        );
        for (final raw in node['sections'] as List) {
          final item = raw as Map;
          yield ReportPdfSection(
            '分节 #${node['node']} · ${item['heading']}',
            item['body'] as String,
            inferred: item['inferred'] as bool,
            references: [
              for (final ref in (item['refs'] as List).cast<int>())
                refs[ref - 1],
            ],
          );
        }
      }
    }

    if (pdf) {
      if (font == null) throw StateError('PDF 导出字体不可用');
      await writeReportPdf(
        destination,
        font,
        ReportPdfMetadata(
          meta['title'] as String,
          meta['book'] as String,
          subtitle: meta['subtitle'] as String,
          containsSpoilers: meta['spoilers'] as bool,
        ),
        sections(),
        cancelled: cancelled,
      );
    } else {
      await destination.create(exclusive: true);
      ownsMarkdown = true;
      final sink = destination.openWrite();
      try {
        String plain(String text) => text.replaceAllMapped(
          RegExp(r'[\\`*_{}\[\]<>#!|]'),
          (m) => '\\${m[0]}',
        );
        sink.writeln(
          '# ${plain(meta['title'] as String)}\n\n${plain(meta['book'] as String)}\n\n${plain(meta['subtitle'] as String)}\n\n${meta['spoilers'] == true ? '可能包含当前阅读范围外的情节、结局与剧透。' : '按所选允许阅读范围生成。'}\n\nAI 分析可能误读，推测不等于事实。普通导出重新导入后是独立报告。\n',
        );
        for (final section in sections()) {
          if (cancelled?.call() == true) throw StateError('报告导出已取消');
          sink.writeln(
            '## ${plain(section.heading)}${section.inferred ? '（分析／推测）' : ''}\n\n${plain(section.body)}\n',
          );
          if (section.references.isNotEmpty) {
            sink.writeln('出处：${section.references.map(plain).join('；')}\n');
          }
          await sink.flush();
        }
      } finally {
        await sink.close();
      }
    }
    return destination;
  } catch (_) {
    if (ownsMarkdown && await destination.exists()) await destination.delete();
    rethrow;
  } finally {
    reader.closeSync();
  }
}

Iterable<String> _lines(RandomAccessFile input) sync* {
  var pending = '';
  final decoder = utf8.decoder;
  // Each snapshot record is at most ~40 KiB. A chunk decoder preserves UTF-8
  // across reads; lines are fed through a bounded sink instead of readAsLines.
  final chunks = <String>[];
  final conversion = decoder.startChunkedConversion(_StringSink(chunks));
  while (true) {
    final bytes = input.readSync(32768);
    if (bytes.isEmpty) break;
    conversion.add(bytes);
    pending += chunks.join();
    chunks.clear();
    while (true) {
      final at = pending.indexOf('\n');
      if (at < 0) break;
      yield pending.substring(0, at);
      pending = pending.substring(at + 1);
    }
    if (pending.length > 100000) throw const FormatException('报告单条快照过长');
  }
  conversion.close();
  pending += chunks.join();
  if (pending.isNotEmpty) yield pending;
}

class _StringSink implements Sink<String> {
  _StringSink(this.chunks);
  final List<String> chunks;
  @override
  void add(String data) => chunks.add(data);
  @override
  void close() {}
}
