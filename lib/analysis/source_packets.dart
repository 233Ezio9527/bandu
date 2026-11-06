import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../core/text_blocks.dart';
import '../core/read_scope.dart';
import '../data/reader_store.dart';

const analysisPacketUnits = 2048;

class AnalysisCancelled implements Exception {
  const AnalysisCancelled();
  @override
  String toString() => '解析准备已取消，未请求 AI';
}

class AnalysisScan {
  bool cancelled = false;
  void cancel() => cancelled = true;
  void check() {
    if (cancelled) throw const AnalysisCancelled();
  }
}

class AnalysisSource {
  const AnalysisSource(
    this.book,
    this.filterVersion,
    this.chapterHash,
    this.chapters, {
    this.revision = 0,
  });
  final BookEntry book;
  final String filterVersion, chapterHash;
  final int chapters;
  final int revision;
  String get dependency =>
      '${book.units}:${book.blocks}:$filterVersion:$chapterHash:$revision';
}

class AnalysisPacket {
  const AnalysisPacket(this.source, this.chapterOrdinal);
  final SourceSelection source;
  final int? chapterOrdinal;
  String get id => 'p-${source.start}-${source.end}';
}

class _DigestResult implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// Metadata scans and source reads use keyset batches. No book-sized string or
/// list of chapter bodies is built, including when a PDF page is much larger
/// than a packet. Offsets always refer to the unmodified UTF-16 source.
class AnalysisSources {
  AnalysisSources(this.store);
  final ReaderStore store;

  Future<BookEntry> book(int id) async {
    final row = await store
        .customSelect(
          '''SELECT b.* FROM books b LEFT JOIN book_library m ON m.book_id=b.id
      WHERE b.id=? AND COALESCE(m.trashed,0)=0''',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    if (row == null) throw StateError('书籍已移除');
    return BookEntry(
      id,
      row.read<String>('title'),
      row.read<String>('path'),
      row.read<int>('units'),
      row.read<int>('blocks'),
      row.read<String>('state'),
      row.read<String>('kind'),
    );
  }

  Future<AnalysisSource> snapshot(int id, AnalysisScan scan) async {
    scan.check();
    final source = await book(id);
    if (source.kind == 'comic') throw StateError('漫画不提供 AI 解析');
    if (source.state != 'ready') throw StateError('请先完成本书的本地导入');
    if (source.kind == 'pdf') {
      final state = await store.pdfIndexState(id);
      if (state?.status != 'complete') {
        throw StateError('请先完成 PDF 本地文字索引，再准备全文解析');
      }
    }
    if (source.units == 0) {
      throw StateError(
        source.kind == 'pdf' ? '没有可用文字层，扫描 PDF 本版只阅读' : '没有可解析的正文',
      );
    }
    final policy = await store.filterPolicy(id);
    final revision = (await store.analysisOptions(id)).revision;
    final result = _DigestResult(), digest = sha256;
    final sink = digest.startChunkedConversion(result);
    var after = -1, count = 0;
    try {
      while (true) {
        scan.check();
        final rows = await store
            .customSelect(
              '''SELECT ordinal,title,start,end FROM chapters
          WHERE book_id=? AND ordinal>? ORDER BY ordinal LIMIT 100''',
              variables: [Variable(id), Variable(after)],
            )
            .get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          final ordinal = row.read<int>('ordinal');
          sink.add(
            utf8.encode(
              jsonEncode([
                ordinal,
                row.read<String>('title'),
                row.read<int>('start'),
                row.read<int>('end'),
              ]),
            ),
          );
          count++;
          after = ordinal;
        }
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      sink.close();
    }
    scan.check();
    final latest = await book(id);
    if (latest.units != source.units ||
        latest.blocks != source.blocks ||
        (await store.filterPolicy(id)).version != policy.version ||
        (await store.analysisOptions(id)).revision != revision) {
      throw StateError('原文或过滤设置已变化，请重新准备');
    }
    return AnalysisSource(
      source,
      policy.version,
      result.value!.toString(),
      count,
      revision: revision,
    );
  }

  Future<void> validate(AnalysisSource source, AnalysisScan scan) async {
    scan.check();
    final current = await snapshot(source.book.id, scan);
    if (current.dependency != source.dependency) {
      throw StateError('原文、目录或过滤设置已变化，请重新准备');
    }
  }

  Stream<TextBlock> _blocks(AnalysisSource source, int start) async* {
    final first = await store
        .customSelect(
          'SELECT ordinal,start FROM blocks WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1',
          variables: [Variable(source.book.id), Variable(start)],
        )
        .getSingleOrNull();
    if (first == null) throw StateError('正文分块缺失');
    var ordinal = first.read<int>('ordinal'),
        position = first.read<int>('start');
    final batch = source.book.kind == 'pdf' ? 1 : 16;
    while (true) {
      // An oversized/corrupt block must not become a book-sized Dart string.
      final rows = await store
          .customSelect(
            '''SELECT ordinal,start,
        CASE WHEN length(CAST(body AS BLOB))<=1048576 THEN body ELSE NULL END body
        FROM blocks WHERE book_id=? AND ordinal>=? ORDER BY ordinal LIMIT ?''',
            variables: [
              Variable(source.book.id),
              Variable(ordinal),
              Variable(batch),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        final body = row.readNullable<String>('body');
        if (body == null) throw StateError('正文分块过大，请重新导入后再解析');
        if (row.read<int>('ordinal') != ordinal ||
            row.read<int>('start') != position) {
          throw StateError('正文分块不连续');
        }
        yield TextBlock(ordinal, position, body);
        ordinal++;
        position += body.length;
      }
    }
    if (position != source.book.units || ordinal != source.book.blocks) {
      throw StateError('正文长度与书籍信息不一致');
    }
  }

  Stream<({int ordinal, int start, int end})> _chapters(
    AnalysisSource source,
    int start,
  ) async* {
    var after = -1;
    while (true) {
      final rows = await store
          .customSelect(
            '''SELECT ordinal,start,end FROM chapters WHERE book_id=?
        AND ordinal>? AND end>? ORDER BY ordinal LIMIT 100''',
            variables: [
              Variable(source.book.id),
              Variable(after),
              Variable(start),
            ],
          )
          .get();
      if (rows.isEmpty) return;
      for (final row in rows) {
        final ordinal = row.read<int>('ordinal'),
            a = row.read<int>('start'),
            z = row.read<int>('end');
        if (a < 0 || z < a || z > source.book.units) {
          throw StateError('章节范围无效，请重新划分章节');
        }
        after = ordinal;
        if (z > a) yield (ordinal: ordinal, start: a, end: z);
      }
    }
  }

  Stream<AnalysisPacket> packets(
    AnalysisSource source,
    AnalysisScan scan, {
    int from = 0,
  }) async* {
    if (from < 0 || from > source.book.units) throw RangeError('解析起点超出正文');
    if (from == source.book.units) return;
    final policy = await store.filterPolicy(source.book.id);
    if (policy.version != source.filterVersion) {
      throw StateError('过滤设置已变化，请重新准备');
    }
    final margin = policy.active ? policy.maxLength - 1 : 0;
    final readStart = (from - margin - analysisPacketUnits).clamp(0, from);
    final blocks = StreamIterator(_blocks(source, readStart));
    final chapters = StreamIterator(_chapters(source, from));
    final buffer = _PacketBuffer(blocks);
    try {
      await buffer.fill(1);
      final blockStart = buffer.firstStart;
      final skip = from - blockStart;
      await buffer.fill(skip + analysisPacketUnits);
      final initial = buffer.peek(
        (skip + analysisPacketUnits).clamp(0, buffer.available),
      );
      var boundaryOffset = 0;
      for (final grapheme in initial.characters) {
        if (boundaryOffset >= skip) break;
        boundaryOffset += grapheme.length;
      }
      if (boundaryOffset != skip) throw StateError('解析起点位于组合字符内部');
      final prefixLength = (from - blockStart).clamp(0, margin);
      buffer.discard(from - blockStart - prefixLength);
      var prefix = buffer.take(prefixLength);
      var chapter = await chapters.moveNext() ? chapters.current : null;
      var offset = from, count = 0;
      while (offset < source.book.units) {
        scan.check();
        while (chapter != null && chapter.end <= offset) {
          chapter = await chapters.moveNext() ? chapters.current : null;
        }
        final boundary = chapter == null
            ? source.book.units
            : offset < chapter.start
            ? chapter.start
            : chapter.end;
        var limit = (boundary - offset).clamp(1, analysisPacketUnits);
        final images = source.book.path.toLowerCase().endsWith('.epub')
            ? await store.imageRanges(source.book.id, offset, offset + limit)
            : const <SourceRange>[];
        final image = images.firstOrNull;
        final inImage = image != null && image.start <= offset;
        if (image != null) {
          limit = (inImage ? image.end - offset : image.start - offset).clamp(
            1,
            limit,
          );
        }
        await buffer.fill(limit + margin + analysisPacketUnits);
        final probe = buffer.peek(
          (limit + analysisPacketUnits).clamp(0, buffer.available),
        );
        var length = 0;
        for (final grapheme in probe.characters) {
          if (length + grapheme.length > limit) break;
          length += grapheme.length;
        }
        if (length == 0) throw StateError('单个组合字符过长，无法安全解析');
        final newline = probe.lastIndexOf('\n', length - 1);
        if (!inImage && newline >= length ~/ 2) length = newline + 1;
        final text = buffer.take(length);
        final lookahead = buffer.peek(margin.clamp(0, buffer.available));
        final hidden = <SourceRange>[
          if (inImage) SourceRange(offset, offset + length),
          if (policy.active)
            for (final range in policy.hidden(
              prefix + text + lookahead,
              start: offset - prefix.length,
            ))
              if (range.end > offset && range.start < offset + length)
                SourceRange(
                  range.start.clamp(offset, offset + length),
                  range.end.clamp(offset, offset + length),
                ),
        ];
        yield AnalysisPacket(
          SourceSelection(
            source.book.id,
            offset,
            offset + length,
            text,
            hidden: hidden,
          ),
          chapter != null && offset >= chapter.start ? chapter.ordinal : null,
        );
        offset += length;
        final nextPrefix = prefix + text;
        prefix = margin == 0
            ? ''
            : nextPrefix.substring(
                (nextPrefix.length - margin).clamp(0, nextPrefix.length),
              );
        if (++count % 32 == 0) {
          scan.check();
          if ((await store.filterPolicy(source.book.id)).version !=
              source.filterVersion) {
            throw StateError('过滤设置已变化，请重新准备');
          }
          await Future<void>.delayed(Duration.zero);
        }
      }
      await buffer.fill(buffer.available + 1);
      if (buffer.available != 0) throw StateError('正文长度与书籍信息不一致');
    } finally {
      await blocks.cancel();
      await chapters.cancel();
    }
  }
}

class _PacketBuffer {
  _PacketBuffer(this.input);
  final StreamIterator<TextBlock> input;
  final _segments = Queue<String>();
  int _head = 0, available = 0, firstStart = 0;
  bool _first = true, _done = false;
  Future<void> fill(int minimum) async {
    while (available < minimum && !_done) {
      if (!await input.moveNext()) {
        _done = true;
        break;
      }
      final block = input.current;
      if (_first) {
        firstStart = block.start;
        _first = false;
      }
      if (block.text.isNotEmpty) {
        _segments.add(block.text);
        available += block.text.length;
      }
    }
  }

  String peek(int units) {
    if (units < 0 || units > available) throw RangeError('解析缓冲范围无效');
    final out = StringBuffer();
    var remaining = units, first = true;
    for (final segment in _segments) {
      final a = first ? _head : 0;
      first = false;
      final n = (segment.length - a).clamp(0, remaining);
      out.write(segment.substring(a, a + n));
      remaining -= n;
      if (remaining == 0) break;
    }
    return out.toString();
  }

  void discard(int units) {
    if (units < 0 || units > available) throw RangeError('解析缓冲范围无效');
    available -= units;
    var remaining = units;
    while (remaining > 0) {
      final n = (_segments.first.length - _head).clamp(0, remaining);
      _head += n;
      remaining -= n;
      if (_head == _segments.first.length) {
        _segments.removeFirst();
        _head = 0;
      }
    }
  }

  String take(int units) {
    final result = peek(units);
    discard(units);
    return result;
  }
}
