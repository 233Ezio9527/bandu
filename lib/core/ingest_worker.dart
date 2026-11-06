import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'text_blocks.dart';
import 'epub_source.dart';
import 'epub_presentation.dart';
import 'epub_navigation.dart';
import 'text_encoding.dart';

typedef BatchWriter = Future<void> Function(List<TextBlock> blocks);

class ImportProgress {
  const ImportProgress(this.bytes, this.totalBytes, this.blocks, this.units);
  final int bytes;
  final int totalBytes;
  final int blocks;
  final int units;
  double get fraction => totalBytes == 0 ? 0 : bytes / totalBytes;
}

class ImportCancelled implements Exception {}

/// One bounded batch in flight. The producer waits for the database ACK.
class IngestJob {
  SendPort? _commands;
  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    _commands?.send('cancel');
  }

  Future<ImportProgress> run(
    String path,
    BatchWriter write,
    void Function(ImportProgress) progress, {
    Future<void> Function(List<ChapterEntry>)? onChapters,
    Future<void> Function(List<EpubRun>)? onPresentation,
    Future<void> Function(List<EpubAnchor>)? onAnchors,
    Future<void> Function(List<EpubLink>)? onLinks,
    Future<void> Function(List<EpubNavEntry>, String)? onNavigation,
    TextEncoding encoding = TextEncoding.utf8,
  }) async {
    final messages = ReceivePort();
    final errors = ReceivePort();
    final exits = ReceivePort();
    final stopped = Completer<void>();
    final exitSubscription = exits.listen((_) {
      if (!stopped.isCompleted) stopped.complete();
    });
    final done = Completer<ImportProgress>();
    late final StreamSubscription<dynamic> subscription;
    final errorSubscription = errors.listen((dynamic error) {
      if (!done.isCompleted) done.completeError(StateError(error.toString()));
    });
    late final Isolate worker;
    try {
      worker = await Isolate.spawn(
        _produce,
        [
          messages.sendPort,
          path,
          onPresentation != null,
          encoding.index,
          onAnchors != null || onLinks != null || onNavigation != null,
        ],
        onError: errors.sendPort,
        onExit: exits.sendPort,
        errorsAreFatal: true,
      );
    } catch (_) {
      await errorSubscription.cancel();
      await exitSubscription.cancel();
      messages.close();
      errors.close();
      exits.close();
      rethrow;
    }
    var writing = Future<void>.value();
    subscription = messages.listen((dynamic message) {
      if (message is SendPort) {
        _commands = message;
        if (_cancelled) _commands!.send('cancel');
        return;
      }
      final m = message as Map<dynamic, dynamic>;
      writing = writing.then((_) async {
        if (done.isCompleted) return;
        switch (m['type']) {
          case 'batch':
            if (_cancelled) {
              _commands?.send('cancel');
              return;
            }
            try {
              final blocks = (m['rows'] as List<dynamic>)
                  .map((dynamic value) {
                    final row = value as List<dynamic>;
                    return TextBlock(
                      row[0] as int,
                      row[1] as int,
                      row[2] as String,
                    );
                  })
                  .toList(growable: false);
              await write(blocks);
              if (onPresentation != null && m['presentation'] != null) {
                await onPresentation(
                  (m['presentation'] as List<dynamic>)
                      .map(
                        (dynamic row) => EpubRun.fromRow(row as List<dynamic>),
                      )
                      .toList(),
                );
              }
              if (onAnchors != null && m['anchors'] != null) {
                await onAnchors(
                  (m['anchors'] as List)
                      .map((dynamic row) => EpubAnchor.fromRow(row as List))
                      .toList(),
                );
              }
              if (onLinks != null && m['links'] != null) {
                await onLinks(
                  (m['links'] as List)
                      .map((dynamic row) => EpubLink.fromRow(row as List))
                      .toList(),
                );
              }
              progress(_readProgress(m));
              _commands?.send(_cancelled ? 'cancel' : 'ack');
            } catch (error, stack) {
              _commands?.send('cancel');
              done.completeError(error, stack);
            }
          case 'done':
            if (_cancelled) {
              done.completeError(ImportCancelled());
            } else {
              try {
                final rows = m['chapters'] as List<dynamic>?;
                if (rows != null && onChapters != null) {
                  await onChapters(
                    rows.map((dynamic row) {
                      final r = row as List<dynamic>;
                      return ChapterEntry(
                        r[0] as String,
                        r[1] as String,
                        r[2] as int,
                        r[3] as int,
                      );
                    }).toList(),
                  );
                }
                if (onNavigation != null && m['navigation'] != null) {
                  await onNavigation(
                    (m['navigation'] as List)
                        .map((dynamic row) => EpubNavEntry.fromRow(row as List))
                        .toList(),
                    m['navigationNotice'] as String? ?? '',
                  );
                }
              } catch (error, stack) {
                done.completeError(error, stack);
                return;
              }
              if (_cancelled) {
                done.completeError(ImportCancelled());
              } else {
                done.complete(_readProgress(m));
              }
            }
          case 'error':
            done.completeError(FormatException(m['message'] as String));
        }
      });
    });
    try {
      return await done.future;
    } finally {
      worker.kill(priority: Isolate.immediate);
      // A kill request is asynchronous. Join the exit notification before the
      // caller may remove a staged original still open in this producer.
      await stopped.future;
      await subscription.cancel();
      await errorSubscription.cancel();
      await exitSubscription.cancel();
      messages.close();
      errors.close();
      exits.close();
      _commands = null;
    }
  }

  ImportProgress _readProgress(Map<dynamic, dynamic> m) => ImportProgress(
    m['bytes'] as int,
    m['total'] as int,
    m['blocks'] as int,
    m['units'] as int,
  );

  static Future<void> _produce(List<dynamic> arguments) async {
    final out = arguments[0] as SendPort;
    final path = arguments[1] as String;
    final capturePresentation = arguments[2] as bool;
    final encoding = TextEncoding.values[arguments[3] as int];
    final captureNavigation = arguments[4] as bool;
    final commands = ReceivePort();
    out.send(commands.sendPort);
    var cancelled = false;
    Completer<void>? acknowledgement;
    final subscription = commands.listen((dynamic message) {
      if (message == 'cancel') cancelled = true;
      if (acknowledgement != null && !acknowledgement!.isCompleted) {
        acknowledgement!.complete();
      }
    });
    final file = File(path);
    var total = await file.length();
    var bytes = 0;
    var blockCount = 0;
    var units = 0;
    final assembler = BlockAssembler();
    var batch = <List<Object>>[];
    var runs = <List<Object?>>[];
    var anchorRows = <List<Object>>[], linkRows = <List<Object>>[];
    Map<String, Object> status(String type) => {
      'type': type,
      'bytes': bytes,
      'total': total,
      'blocks': blockCount,
      'units': units,
    };
    Future<void> flush() async {
      if ((batch.isEmpty &&
              runs.isEmpty &&
              anchorRows.isEmpty &&
              linkRows.isEmpty) ||
          cancelled) {
        return;
      }
      acknowledgement = Completer<void>();
      out.send({
        ...status('batch'),
        'rows': batch,
        'presentation': runs,
        if (captureNavigation) 'anchors': anchorRows,
        if (captureNavigation) 'links': linkRows,
      });
      batch = [];
      runs = [];
      anchorRows = [];
      linkRows = [];
      await acknowledgement!.future;
      acknowledgement = null;
    }

    Future<void> collect(Iterable<TextBlock> blocks) async {
      for (final block in blocks) {
        if (cancelled) break;
        batch.add([block.ordinal, block.start, block.text]);
        blockCount++;
        units = block.end;
        if (batch.length == 32) await flush();
      }
    }

    try {
      var first = true;
      final epub = path.toLowerCase().endsWith('.epub')
          ? EpubSource(
              path,
              capturePresentation: capturePresentation,
              captureNavigation: captureNavigation,
            )
          : null;
      final source =
          epub?.read() ??
          file
              .openRead()
              .map((data) {
                bytes += data.length;
                return data;
              })
              .transform(decoderFor(encoding));
      await for (var text in source) {
        if (cancelled) break;
        if (epub != null) {
          bytes = epub.compressedRead;
          total = epub.compressedTotal;
          for (final run in epub.presentation) {
            runs.add(run.toRow());
            if (runs.length + anchorRows.length + linkRows.length >= 256) {
              await flush();
            }
          }
          epub.presentation.clear();
          for (final anchor in epub.anchors) {
            anchorRows.add(anchor.toRow());
            if (anchorRows.length + linkRows.length + runs.length >= 256) {
              await flush();
            }
          }
          epub.anchors.clear();
          for (final link in epub.links) {
            linkRows.add(link.toRow());
            if (anchorRows.length + linkRows.length + runs.length >= 256) {
              await flush();
            }
          }
          epub.links.clear();
        }
        if (first) {
          if (epub == null) {
            text = text.startsWith('\uFEFF') ? text.substring(1) : text;
          }
          first = false;
        }
        await collect(assembler.add(text));
      }
      if (!cancelled) {
        if (epub != null) {
          for (final run in epub.presentation) {
            runs.add(run.toRow());
            if (runs.length + anchorRows.length + linkRows.length >= 256) {
              await flush();
            }
          }
          epub.presentation.clear();
          for (final anchor in epub.anchors) {
            anchorRows.add(anchor.toRow());
            if (anchorRows.length + linkRows.length + runs.length >= 256) {
              await flush();
            }
          }
          epub.anchors.clear();
          for (final link in epub.links) {
            linkRows.add(link.toRow());
            if (anchorRows.length + linkRows.length + runs.length >= 256) {
              await flush();
            }
          }
          epub.links.clear();
        }
        await collect(assembler.finish());
        await flush();
      }
      out.send({
        ...status('done'),
        if (epub != null && !cancelled)
          'chapters': epub.chapters
              .map((c) => [c.title, c.path, c.start, c.end])
              .toList(),
        if (epub != null && !cancelled && captureNavigation)
          'navigation': epub.navigation.map((entry) => entry.toRow()).toList(),
        if (epub != null && !cancelled && captureNavigation)
          'navigationNotice': epub.navigationNotice,
      });
    } catch (error) {
      out.send({'type': 'error', 'message': '文本导入失败：$error'});
    } finally {
      await subscription.cancel();
      commands.close();
    }
  }
}
