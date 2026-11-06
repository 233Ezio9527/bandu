import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../data/reader_store.dart';
import '../reports/pdf_export.dart';
import 'context_export.dart';

/// Export a consistent snapshot, one saved summary and its original inputs.
Future<File> exportSummaryPdf(
  ReaderStore store,
  Directory work,
  int runId,
  Uint8List font,
) async {
  await work.create(recursive: true);
  final snapshot = p.join(work.path, 'summary.sqlite');
  await store.customStatement('VACUUM INTO ?', [snapshot]);
  return Isolate.run(() => _write(snapshot, work.path, runId, font));
}

Iterable<ReportPdfSection> _parts(String heading, String body) sync* {
  if (body.isEmpty) {
    yield ReportPdfSection(heading, '（无内容）');
    return;
  }
  var start = 0, part = 0;
  while (start < body.length) {
    var end = (start + 12000).clamp(0, body.length);
    if (end < body.length && end > start) {
      final unit = body.codeUnitAt(end - 1);
      if (unit >= 0xd800 && unit <= 0xdbff) end--;
    }
    yield ReportPdfSection(
      part == 0 ? heading : '$heading（续 ${part + 1}）',
      body.substring(start, end),
    );
    start = end;
    part++;
  }
}

Future<File> _write(
  String snapshot,
  String work,
  int runId,
  Uint8List font,
) async {
  final db = sqlite3.open(snapshot, mode: OpenMode.readOnly);
  try {
    db.execute('PRAGMA cache_size=-4096');
    final rows = db.select(
      "SELECT r.*,b.title book_title,EXISTS(SELECT 1 FROM removed_generated c WHERE c.kind='idea_run' AND c.row_id=r.id) body_removed FROM idea_runs r JOIN books b ON b.id=r.book_id WHERE r.id=? AND r.kind='summary' AND r.status<>'running'",
      [runId],
    );
    if (rows.isEmpty) throw StateError('请先完成或停止总结，再导出');
    final run = rows.single;
    Iterable<ReportPdfSection> sections() sync* {
      yield ReportPdfSection(
        '导出说明',
        '总结 #$runId；状态：${run['status']}。人工整理、AI 原稿及生成时的原始点子分别保留。未保存的草稿不包含在此文件中。AI 分析可能误读，请核对原文。',
      );
      yield* _parts(
        'AI 原稿',
        run['body_removed'] == 1
            ? 'AI 正文已手动清理；原始点子、已保存的摘录及读者整理稿保留。'
            : run['content'] as String,
      );
      final snapshot = jsonDecode(run['snapshot'] as String) as Map;
      if (snapshot['readerEditOnly'] == true) {
        yield const ReportPdfSection('讨论起点', '从读者整理稿重新讨论；未带入已清理的 AI 原稿及更早回答。');
      }
      if (run['parent_id'] != null) {
        yield* _parts('本次追问', run['question'] as String);
        yield ReportPdfSection(
          '所选分支',
          '接续总结 #${run['parent_id']}。${snapshot['omitted'] == true ? '更早前文已省略；以下仅列出本次实际带入的分支记录。' : '以下列出本次实际带入的分支记录。'}',
        );
        final context = snapshot['context'];
        if (context is! List ||
            context.length > 12 ||
            context.any((id) => id is! int || id <= 0)) {
          throw StateError('总结分支上下文不完整');
        }
        for (final id in context.reversed) {
          final parents = db.select(
            "SELECT r.*,EXISTS(SELECT 1 FROM removed_generated c WHERE c.kind='idea_run' AND c.row_id=r.id) body_removed FROM idea_runs r WHERE r.id=? AND r.kind='summary' AND r.book_id=?",
            [id, run['book_id']],
          );
          if (parents.isEmpty) throw StateError('总结分支前文已不存在，未导出');
          final parent = parents.single;
          yield* _parts('分支问题 #$id', parent['question'] as String);
          final parentSnapshot =
              jsonDecode(parent['snapshot'] as String) as Map;
          final edit = parentSnapshot['summaryEdit'];
          if (edit is Map && edit['body'] is String) {
            yield* _parts(
              '分支读者整理稿 #${edit['id']}（主观编辑）',
              edit['body'] as String,
            );
          }
          yield* _parts(
            '分支 AI 前文 #$id',
            parent['body_removed'] == 1
                ? 'AI 正文已手动清理；此处仅保留分支身份。'
                : parent['content'] as String,
          );
        }
        final edit = snapshot['summaryEdit'];
        if (edit is Map && edit['body'] is String) {
          yield* _parts(
            '本次采用的读者整理稿 #${edit['id']}（主观编辑）',
            edit['body'] as String,
          );
        }
      }
      final notes = snapshot['notes'];
      if (notes is List) {
        for (final note in notes.whereType<Map>()) {
          yield* _parts(
            '原始点子 #${note['id']} · 来源书 #${note['book']}',
            note['body'] as String,
          );
          if ((note['excerpt'] ?? '') != '') {
            yield* _parts(
              '点子 #${note['id']} 带入的解释片段',
              note['excerpt'] as String,
            );
          }
          for (final part in ideaContextExport(
            note['attachments'],
            bookId: (note['book'] ?? run['book_id']) as int,
            explanationId: note['explanation'] as int?,
            excerpt: (note['excerpt'] ?? '') as String,
          )) {
            yield* _parts('点子 #${note['id']} · ${part.heading}', part.body);
          }
        }
      }
      var last = 0;
      while (true) {
        final edits = db.select(
          'SELECT id,body,created FROM idea_summary_edits WHERE run_id=? AND id>? ORDER BY id LIMIT 20',
          [runId, last],
        );
        if (edits.isEmpty) break;
        for (final edit in edits) {
          yield* _parts(
            '人工整理 #${edit['id']} · ${edit['created']}',
            edit['body'] as String,
          );
          last = edit['id'] as int;
        }
      }
    }

    final title = run['book_title'] as String;
    final safeTitle = title.length <= 180 ? title : title.substring(0, 179);
    final file = File(p.join(work, 'summary-$runId.pdf'));
    await writeReportPdf(
      file,
      font,
      ReportPdfMetadata(
        '灵感总结',
        safeTitle,
        subtitle: '原始点子、AI 原稿与已保存整理版本',
        scopeNote: '读者点子与总结整理稿',
      ),
      sections(),
    );
    return file;
  } finally {
    db.close();
  }
}
