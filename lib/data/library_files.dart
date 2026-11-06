import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'reader_store.dart';
import '../ideas/context_export.dart';
import '../ideas/revision_context.dart';

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  if (bytes < 1073741824) return '${(bytes / 1048576).toStringAsFixed(1)} MiB';
  return '${(bytes / 1073741824).toStringAsFixed(2)} GiB';
}

/// Android's generic file-picker save API requires the entire file in bytes.
/// Use SAF + a native buffered copy instead, including for multi-GB backups.
Future<bool> saveGeneratedFile(File source) async {
  if (Platform.isAndroid) {
    return await const MethodChannel('dev.bandu/files').invokeMethod<bool>(
          'export',
          {'path': source.path, 'name': p.basename(source.path)},
        ) ??
        false;
  }
  final destination = await FilePicker.platform.saveFile(
    dialogTitle: '保存导出文件',
    fileName: p.basename(source.path),
  );
  if (destination == null) return false;
  if (p.equals(source.path, destination)) return true;
  final sink = File(destination).openWrite();
  try {
    await sink.addStream(source.openRead());
    await sink.flush();
  } finally {
    await sink.close();
  }
  return true;
}

Future<File> exportIdeas(
  ReaderStore store,
  Directory work, {
  int? bookId,
  bool json = false,
}) async {
  await work.create(recursive: true);
  final snapshot = p.join(work.path, 'ideas.sqlite');
  await store.customStatement('VACUUM INTO ?', [snapshot]);
  return Isolate.run(() => _export(snapshot, work.path, bookId, json));
}

Future<File> _export(
  String snapshot,
  String work,
  int? bookId,
  bool json,
) async {
  final db = sqlite3.open(snapshot, mode: OpenMode.readOnly);
  final file = File(
    p.join(
      work,
      'ideas-${bookId ?? 'all'}-${DateTime.now().millisecondsSinceEpoch}.${json ? 'json' : 'md'}',
    ),
  );
  final sink = file.openWrite();
  try {
    db.execute('PRAGMA cache_size=-8192');
    if (json) {
      sink.write('{"format":"bandu-ideas","version":1,"ideas":[');
    } else {
      sink.writeln('# 灵感导出\n\n原始点子与 AI 讨论分别保留。AI 内容属于解读与推测。\n');
    }
    var last = 0, count = 0;
    while (true) {
      final rows = db.select(
        '''SELECT i.*,b.title AS book_title FROM ideas i
        JOIN books b ON b.id=i.book_id WHERE i.id>?
        AND NOT EXISTS(SELECT 1 FROM book_library m WHERE m.book_id=b.id AND m.trashed<>0)
        ${bookId == null ? '' : 'AND i.book_id=?'} ORDER BY i.id LIMIT 20''',
        [last, ?bookId],
      );
      if (rows.isEmpty) break;
      for (final r in rows) {
        if (json) {
          if (count > 0) sink.write(',');
          sink.write(jsonEncode(r));
        } else {
          sink.writeln(
            '## 点子 #${r['id']} · ${_heading(r['book_title'] as String)}${(r['title'] as String).isEmpty ? '' : ' · ${_heading(r['title'] as String)}'}\n',
          );
          sink.writeln('记录时间：${r['created']}\n\n标签：${r['tags']}\n\n### 原始点子\n');
          sink.writeln(
            '收藏：${r['favorite'] == 1 ? '是' : '否'}；已删除：${r['deleted'] == 1 ? '是（可在书库恢复）' : '否'}\n',
          );
          sink.writeln(
            (r['body'] as String).split('\n').map((l) => '> $l').join('\n'),
          );
          if ((r['excerpt'] as String).isNotEmpty) {
            sink.writeln(
              '\n### 带入的 AI 解释片段（解释 #${r['explanation_id']}）\n\n${r['excerpt']}',
            );
          }
          for (final part in ideaContextExport(
            r['attachments'],
            bookId: r['book_id'] as int,
            explanationId: r['explanation_id'] as int?,
            excerpt: r['excerpt'] as String,
          )) {
            sink.writeln('\n### ${part.heading}\n\n${part.body}\n');
          }
          sink.writeln();
        }
        last = r['id'] as int;
        count++;
      }
      await sink.flush();
    }
    sink.write(json ? '],"runs":[' : '\n# 讨论与总结历史\n\n');
    last = 0;
    count = 0;
    while (true) {
      final rows = db.select(
        '''SELECT r.*,b.title AS book_title,
        EXISTS(SELECT 1 FROM removed_generated c WHERE c.kind='idea_run' AND c.row_id=r.id) body_removed FROM idea_runs r
        JOIN books b ON b.id=r.book_id WHERE r.id>?
        AND NOT EXISTS(SELECT 1 FROM book_library m WHERE m.book_id=b.id AND m.trashed<>0)
        ${bookId == null ? '' : 'AND r.book_id=?'} ORDER BY r.id LIMIT 20''',
        [last, ?bookId],
      );
      if (rows.isEmpty) break;
      for (final r in rows) {
        if (json) {
          if (count > 0) sink.write(',');
          sink.write(jsonEncode(r));
        } else {
          sink.writeln(
            '## ${r['kind'] == 'summary' ? '总结' : '讨论'} #${r['id']} · ${_heading(r['book_title'] as String)}\n',
          );
          sink.writeln(
            '点子：${r['idea_id'] ?? '所选多条'}；前文版本：${r['parent_id'] ?? '无'}；状态：${r['status']}\n',
          );
          sink.writeln('提问：${r['question']}\n\n${r['content']}\n');
          if (r['body_removed'] == 1) {
            sink.writeln('AI 正文已手动清理；原始点子、已保存的摘录及读者整理稿保留。\n');
          }
          final snapshot = jsonDecode(r['snapshot'] as String) as Map;
          if (snapshot['readerEditOnly'] == true) {
            sink.writeln('从读者整理稿重新讨论；未带入已清理的 AI 原稿及更早回答。\n');
          }
          final edit = snapshot['summaryEdit'];
          if (edit is Map && edit['body'] is String) {
            sink.writeln(
              '### 本次采用的读者整理稿 #${edit['id']}（主观编辑，来源总结 #${edit['run']}）\n\n${edit['body']}\n',
            );
          }
          final notes = snapshot['notes'];
          if (notes is List) {
            sink.writeln('### 本次采用的原始点子快照\n');
            for (final note in notes.whereType<Map>()) {
              sink.writeln(
                '点子 #${note['id']} · 来源书 #${note['book']}\n\n${note['body']}\n',
              );
              if ((note['excerpt'] ?? '') != '') {
                sink.writeln('带入的解释片段：\n\n${note['excerpt']}\n');
              }
              for (final part in ideaContextExport(
                note['attachments'],
                bookId: (note['book'] ?? r['book_id']) as int,
                explanationId: note['explanation'] as int?,
                excerpt: (note['excerpt'] ?? '') as String,
              )) {
                sink.writeln('#### ${part.heading}\n\n${part.body}\n');
              }
            }
          }
        }
        last = r['id'] as int;
        count++;
      }
      await sink.flush();
    }
    sink.write(
      json ? '],"revisions":[' : '\n# 点子修改历史\n\n旧版本单独保留，当前点子仍在前文。\n\n',
    );
    last = 0;
    count = 0;
    while (true) {
      final rows = db.select(
        '''SELECT v.*,i.book_id,b.title AS book_title FROM idea_revisions v
        JOIN ideas i ON i.id=v.idea_id JOIN books b ON b.id=i.book_id
        WHERE v.id>? AND NOT EXISTS(SELECT 1 FROM book_library m WHERE m.book_id=b.id AND m.trashed<>0)
        ${bookId == null ? '' : 'AND i.book_id=?'} ORDER BY v.id LIMIT 20''',
        [last, ?bookId],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        if (json) {
          if (count > 0) sink.write(',');
          sink.write(jsonEncode(row));
        } else {
          sink.writeln(
            '## 点子 #${row['idea_id']} · 修改前版本 #${row['id']} · ${_heading(row['book_title'] as String)}\n',
          );
          sink.writeln(
            '标题：${_heading(row['title'] as String)}\n\n版本时间：${row['created']}\n\n标签：${row['tags']}\n',
          );
          sink.writeln(
            (row['body'] as String)
                .split('\n')
                .map((line) => '> $line')
                .join('\n'),
          );
          final context = IdeaRevisionContext.decode(
            row['context'],
            bookId: row['book_id'] as int,
          );
          if (context != null) {
            if (context.legacy.excerpt.isNotEmpty) {
              sink.writeln(
                '\n旧解释 #${context.legacy.explanationId}\n\n${context.legacy.excerpt}\n',
              );
            }
            for (final part in ideaContextExport(
              context.attachments.map((item) => item.toJson()).toList(),
              bookId: row['book_id'] as int,
              explanationId: context.legacy.explanationId,
              excerpt: context.legacy.excerpt,
            )) {
              sink.writeln('\n### ${part.heading}\n\n${part.body}\n');
            }
          }
          sink.writeln();
        }
        last = row['id'] as int;
        count++;
      }
      await sink.flush();
    }
    final hasSummaryEdits = db
        .select(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='idea_summary_edits'",
        )
        .isNotEmpty;
    if (hasSummaryEdits) {
      sink.write(
        json
            ? '],"summaryEdits":['
            : '\n# 人工整理的总结版本\n\nAI 原稿和原始点子分别保留；以下是人工整理稿。\n\n',
      );
      last = 0;
      count = 0;
      while (true) {
        final rows = db.select(
          '''SELECT e.*,r.book_id,b.title AS book_title FROM idea_summary_edits e JOIN idea_runs r ON r.id=e.run_id JOIN books b ON b.id=r.book_id
          WHERE e.id>? AND NOT EXISTS(SELECT 1 FROM book_library m WHERE m.book_id=b.id AND m.trashed<>0)
          ${bookId == null ? '' : 'AND r.book_id=?'} ORDER BY e.id LIMIT 20''',
          [last, ?bookId],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          if (json) {
            if (count > 0) sink.write(',');
            sink.write(jsonEncode(row));
          } else {
            sink.writeln(
              '## 整理版本 #${row['id']} · 原总结 #${row['run_id']} · ${_heading(row['book_title'] as String)}\n\n版本时间：${row['created']}\n\n${row['body']}\n',
            );
          }
          last = row['id'] as int;
          count++;
        }
        await sink.flush();
      }
    }
    if (json) sink.write(']}');
    await sink.flush();
  } finally {
    db.close();
    await sink.close();
  }
  return file;
}

String _heading(String value) =>
    value.replaceAll(RegExp(r'[\r\n]'), ' ').replaceAll('#', r'\#');

/// Disk usage, not memory usage. Traverse one directory at a time and never
/// follow links. Retained older libraries are included in the total.
Future<Map<String, int>> libraryDiskUsage(
  Directory container,
  Directory active, {
  Map<String, String> sourceCategories = const {},
}) => Isolate.run(() async {
  final result = <String, int>{
    '原始书籍': 0,
    '当前原文（含共享）': 0,
    '仅旧版原文': 0,
    '仅回收站原文': 0,
    '书籍封面': 0,
    '数据库与索引': 0,
    '图片缓存': 0,
    '升级快照': 0,
    '托管本地备份包': 0,
    '保留书库与待恢复数据': 0,
    '临时文件': 0,
    '凭据与其他': 0,
  };
  final stack = <Directory>[container];
  while (stack.isNotEmpty) {
    final directory = stack.removeLast();
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is Directory) {
        stack.add(entry);
      } else if (entry is File) {
        final relative = p.relative(entry.path, from: active.path);
        final parts = p.split(relative);
        String category;
        if (!p.isWithin(active.path, entry.path) ||
            parts.first == 'restored-libraries') {
          category = '保留书库与待恢复数据';
        } else if (parts.contains('.bandu-epub-cache') ||
            parts.contains('.bandu-comic-cache')) {
          category = '图片缓存';
        } else if (parts.first == 'originals') {
          final normalized = p.normalize(p.absolute(entry.path));
          final key = Platform.isWindows
              ? normalized.toLowerCase()
              : normalized;
          final assigned = sourceCategories[key];
          category = ['当前原文（含共享）', '仅旧版原文', '仅回收站原文'].contains(assigned)
              ? assigned!
              : '原始书籍';
        } else if (parts.first == 'covers') {
          category = '书籍封面';
        } else if (p.extension(entry.path).toLowerCase() == '.bandu') {
          category = '托管本地备份包';
        } else if (parts.first == 'migration-backups') {
          category = '升级快照';
        } else if (parts.first == '.maintenance') {
          category = '临时文件';
        } else if (p.basename(entry.path).startsWith('reader.sqlite')) {
          category = '数据库与索引';
        } else {
          category = '凭据与其他';
        }
        result[category] = result[category]! + await entry.length();
      }
    }
  }
  return result;
});
