import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../ai/models.dart';
import '../data/reader_store.dart';
import 'controller.dart';
import 'snapshot_writer.dart';
import 'structured_report.dart';
import 'snapshot_scope.dart';

/// A bounded JSON-lines snapshot separates database/scope checks from CPU-heavy
/// PDF layout. The worker never opens the user's live database or an API.
Future<File> snapshotReport(
  ReportController controller,
  StoredReport report,
  Directory work, {
  bool details = false,
  bool pdf = false,
  bool spoilersAcknowledged = false,
  bool currentScopeOnly = false,
  bool Function()? cancelled,
}) async {
  final chosen = await selectReportExportNodes(
    controller,
    report,
    currentScopeOnly: currentScopeOnly,
    details: details,
    spoilersAcknowledged: spoilersAcknowledged,
    cancelled: cancelled,
  );
  final store = controller.store,
      book = await store
          .customSelect(
            'SELECT title,units FROM books WHERE id=?',
            variables: [Variable(report.bookId)],
          )
          .getSingle();
  final count = chosen.length;
  if (count == 0) {
    throw StateError(
      currentScopeOnly
          ? '当前允许范围内没有可导出的已完成安全分节'
          : '总报告尚未完成，可选择包含已完成分节，或继续生成后再导出',
    );
  }
  if (pdf && count > 300) throw StateError('完整报告分节较多，请导出 Markdown，或只导出总报告 PDF');
  await work.create(recursive: true);
  final file = File(p.join(work.path, 'report-snapshot.jsonl'));
  await file.create(exclusive: true);
  final sink = file.openWrite();
  try {
    final coverage = await reportExportCoverage(store, [
      for (final node in chosen) node.id,
    ]);
    final original = CompanionSettings.decode(jsonEncode(report.settings));
    final currentSettings = await controller.repository.settings(report.bookId);
    sink.writeln(
      jsonEncode({
        'title': '深度拆书报告',
        'book': book.read<String>('title'),
        'subtitle': '报告 #${report.id} · ${report.created}',
        'focus': report.focus,
        'spoilers': currentScopeOnly
            ? !currentSettings.strict
            : spoilersAcknowledged || !original.strict,
        'reportId': report.id,
        'bookId': report.bookId,
        'scopeMode': currentScopeOnly ? 'currentAllowed' : 'wholeReport',
        'selectionDescription': currentScopeOnly
            ? '本文件只含当前允许范围内、完整依赖均已核验的安全分节；含范围外资料的上层总摘要已排除。'
            : (details ? '包含总报告及已完成分节。' : '本文件仅含总报告；原文出处可在伴读书库的分节分析中核对。'),
        'status': report.status,
        'coverage':
            '本次使用 ${coverage.materials} 段解析资料，覆盖 ${coverage.units} / ${book.read<int>('units')} 个原文 UTF-16 单元；过滤及缺失资料可能使覆盖不完整。',
        'details': details,
      }),
    );
    for (var batch = 0; batch < chosen.length; batch += 10) {
      final nodes = chosen.skip(batch).take(10);
      for (final node in nodes) {
        if (cancelled?.call() == true) throw StateError('导出已取消');
        final version = await store.reportVersion(node.id, complete: true);
        if (version == null) throw StateError('报告版本缺失');
        await store.requireGeneratedAvailable('report_version', version.id);
        final parsed = StructuredReport.parse(jsonEncode(version.parsed), 4);
        final refs = <String>[];
        if (node.level == 0) {
          final inputs = await store
              .customSelect(
                'SELECT output_id FROM report_inputs WHERE node_id=? ORDER BY ordinal',
                variables: [Variable(node.id)],
              )
              .get();
          for (final input in inputs) {
            final m = await controller.material(input.read<int>('output_id'));
            refs.add(
              '资料 #${m.outputId} · 原文 [${m.source.start},${m.source.end})',
            );
          }
        } else {
          final inputs = await store
              .customSelect(
                'SELECT child_id FROM report_edges WHERE parent_id=? ORDER BY ordinal',
                variables: [Variable(node.id)],
              )
              .get();
          refs.addAll([
            for (final input in inputs) '报告分节 #${input.read<int>('child_id')}',
          ]);
        }
        sink.writeln(
          jsonEncode({
            'node': node.id,
            'level': node.level,
            'ordinal': node.ordinal,
            'version': version.id,
            'references': refs,
            'brief': parsed.brief,
            'sections': [for (final s in parsed.sections) s.toJson()],
          }),
        );
      }
      await sink.flush();
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
  await validateReportSnapshot(
    controller,
    report,
    file,
    currentScopeOnly: currentScopeOnly,
    spoilersAcknowledged: spoilersAcknowledged,
    cancelled: cancelled,
  );
  return file;
}

/// Recheck exactly the frozen exported nodes after layout and before handing
/// bytes to a saver. A safe partial export must not validate unrelated hidden
/// nodes; acknowledged full export still checks source/filter/removal identity.
Future<void> validateReportSnapshot(
  ReportController controller,
  StoredReport report,
  File snapshot, {
  required bool currentScopeOnly,
  required bool spoilersAcknowledged,
  bool Function()? cancelled,
}) async {
  final nodes = <int>[];
  var first = true;
  await for (final line
      in snapshot
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
    if (cancelled?.call() == true) throw StateError('导出已取消');
    if (line.length > 65536) throw const FormatException('报告快照单节超出可用范围');
    final value = jsonDecode(line) as Map;
    if (first) {
      first = false;
      if (value['reportId'] != report.id ||
          value['bookId'] != report.bookId ||
          value['scopeMode'] !=
              (currentScopeOnly ? 'currentAllowed' : 'wholeReport')) {
        throw StateError('报告快照身份或范围不符');
      }
      continue;
    }
    final node = value['node'] as int, version = value['version'] as int;
    final stored = await controller.store
        .customSelect(
          '''SELECT v.status FROM report_versions v
      JOIN report_nodes n ON n.id=v.node_id WHERE v.id=? AND v.node_id=? AND n.report_id=?''',
          variables: [Variable(version), Variable(node), Variable(report.id)],
        )
        .getSingleOrNull();
    if (stored?.read<String>('status') != 'complete') {
      throw StateError('导出所用报告版本已变化或被清理');
    }
    await controller.store.requireGeneratedAvailable('report_version', version);
    nodes.add(node);
    if (nodes.length == 20) {
      final allowed = await controller.readableNodes(
        report,
        nodes,
        spoilersAcknowledged: !currentScopeOnly && spoilersAcknowledged,
      );
      if (allowed.length != nodes.length) {
        throw ReportSpoilerRestriction('导出期间允许范围已收紧，请重新选择当前范围导出');
      }
      nodes.clear();
    }
  }
  if (first) throw const FormatException('报告快照为空');
  if (nodes.isNotEmpty) {
    final allowed = await controller.readableNodes(
      report,
      nodes,
      spoilersAcknowledged: !currentScopeOnly && spoilersAcknowledged,
    );
    if (allowed.length != nodes.length) {
      throw ReportSpoilerRestriction('导出期间允许范围已收紧，请重新选择当前范围导出');
    }
  }
  // Scope callbacks above may await while cleanup removes the particular
  // exported version. Another complete version can keep its node/report valid,
  // so checking the dependency closure alone does not protect the frozen bytes.
  // Finish with one consistent local read of every selected version. There are
  // no permission callbacks inside this transaction, and only20 identities are
  // retained at a time; cleanup is never awaited while holding this read.
  await controller.store.transaction(() async {
    await controller.validateReadingStructure(
      (await controller.store.report(report.id))!,
    );
    final selected = <(int, int)>[];
    var header = true;
    await for (final line
        in snapshot
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (cancelled?.call() == true) throw StateError('导出已取消');
      if (line.length > 65536) throw const FormatException('报告快照单节超出可用范围');
      final value = jsonDecode(line) as Map;
      if (header) {
        header = false;
        if (value['reportId'] != report.id ||
            value['bookId'] != report.bookId ||
            value['scopeMode'] !=
                (currentScopeOnly ? 'currentAllowed' : 'wholeReport')) {
          throw StateError('报告快照身份或范围不符');
        }
        continue;
      }
      selected.add((value['node'] as int, value['version'] as int));
      if (selected.length == 20) {
        await _requireFrozenVersions(controller.store, report.id, selected);
        selected.clear();
      }
    }
    if (header) throw const FormatException('报告快照为空');
    if (selected.isNotEmpty) {
      await _requireFrozenVersions(controller.store, report.id, selected);
    }
    if (cancelled?.call() == true) throw StateError('导出已取消');
  });
}

Future<void> _requireFrozenVersions(
  ReaderStore store,
  int report,
  List<(int, int)> selected,
) async {
  final found = await store
      .customSelect(
        '''WITH selected(node_id,version_id) AS (
      VALUES ${List.filled(selected.length, '(?,?)').join(',')}
    ) SELECT COUNT(*) n FROM selected s
    JOIN report_versions v ON v.id=s.version_id AND v.node_id=s.node_id
    JOIN report_nodes n ON n.id=s.node_id
    WHERE n.report_id=? AND v.status='complete'
      AND NOT EXISTS (SELECT 1 FROM removed_generated r
        WHERE r.kind='report_version' AND r.row_id=v.id)''',
        variables: [
          for (final (node, version) in selected) ...[
            Variable(node),
            Variable(version),
          ],
          Variable(report),
        ],
      )
      .getSingle();
  if (found.read<int>('n') != selected.length) {
    throw StateError('导出所用报告版本已变化或被清理');
  }
}

class ReportExportJob {
  Isolate? _isolate;
  SendPort? _control;
  bool _cancelled = false, _started = false;
  void cancel() {
    _cancelled = true;
    _control?.send('cancel');
  }

  Future<File> run(File snapshot, File destination, {required bool pdf}) async {
    if (_started || _cancelled) throw StateError('导出任务已结束');
    _started = true;
    final port = ReceivePort(), result = Completer<File>();
    var outputProduced = false;
    // Cancellation may arrive during asset loading, before the await below.
    unawaited(
      result.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    final exitPort = ReceivePort(), exited = Completer<void>();
    final exitSubscription = exitPort.listen((_) {
      if (!exited.isCompleted) exited.complete();
      Timer(const Duration(milliseconds: 20), () {
        if (!result.isCompleted) {
          result.completeError(StateError('导出工作进程已退出，请重新导出'));
        }
      });
    });
    final subscription = port.listen((message) {
      if (result.isCompleted) return;
      if (message is Map && message['ready'] is SendPort) {
        _control = message['ready'] as SendPort;
        if (_cancelled) _control!.send('cancel');
      } else if (message is Map && message['ok'] is String) {
        outputProduced = true;
        if (_cancelled) {
          result.completeError(StateError('导出已取消，未保存文件'));
        } else {
          result.complete(File(message['ok'] as String));
        }
      } else if (message is Map && message['error'] is String) {
        result.completeError(StateError(message['error'] as String));
      } else if (message is List || message == null) {
        result.completeError(StateError('导出工作进程已中断，请重新导出'));
      }
    });
    try {
      final font = pdf ? await _reportFont() : null;
      if (_cancelled) throw StateError('导出已取消');
      _isolate = await Isolate.spawn(
        _exportWorker,
        [port.sendPort, snapshot.path, destination.path, pdf, font],
        onError: port.sendPort,
        onExit: exitPort.sendPort,
      );
      if (_cancelled) cancel();
      return await result.future;
    } finally {
      _isolate?.kill(priority: Isolate.immediate);
      if (_isolate != null) {
        await exited.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
      }
      _isolate = null;
      _control = null;
      await subscription.cancel();
      await exitSubscription.cancel();
      port.close();
      exitPort.close();
      if (_cancelled && outputProduced && await destination.exists()) {
        await destination.delete();
      }
    }
  }
}

Future<TransferableTypedData> _reportFont() async {
  final data = await rootBundle.load('assets/fonts/BanduReportSC-Regular.ttf');
  return TransferableTypedData.fromList([
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  ]);
}

void _exportWorker(List<Object?> args) async {
  final port = args[0] as SendPort;
  final control = ReceivePort();
  var cancelled = false;
  control.listen((_) => cancelled = true);
  port.send({'ready': control.sendPort});
  try {
    final result = await writeReportSnapshot(
      File(args[1] as String),
      File(args[2] as String),
      pdf: args[3] as bool,
      font: (args[4] as TransferableTypedData?)?.materialize().asUint8List(),
      cancelled: () => cancelled,
    );
    port.send({'ok': result.path});
  } catch (error) {
    port.send({'error': '$error'});
  } finally {
    control.close();
  }
}
