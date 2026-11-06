// Diagnostic-only fixture output; never imported by the normal app entry.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../ai/models.dart';
import '../ai/repository.dart';
import '../core/read_scope.dart';
import '../data/reader_store.dart';
import '../reports/export.dart';
import '../ui/book_chat.dart';
import '../ui/explanation_view.dart';
import '../ui/ai_markdown.dart';
import '../ui/reports_page.dart';

Future<void> runReportMemoryProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  // Seed one explicitly synthetic local result. No model or transport is used.
  final preparation = jsonDecode(
    await File('${root.path}/analysis-preparation.json').readAsString(),
  ) as Map;
  final job = preparation['jobId'] as int;
  final segment = (await store.nextAnalysisSegment(job, full: true))!;
  final source = await store.selection(1, segment.start, segment.end);
  // Grant this one fixture packet explicitly; preparation itself grants no read
  // permission. The remaining 20M-book descriptors stay pending and unrequested.
  await store.markRead(1, [SourceRange(source.start, source.end)]);
  final preferences = await AiRepository(store).settings(1);
  await AiRepository(store).saveSettings(
    1,
    CompanionSettings.decode(
      jsonEncode({...preferences.toJson(), 'historicalRead': true}),
    ),
  );
  String hash(String text) => sha256.convert(utf8.encode(text)).toString();
  final output = await store.createAnalysisOutput(
    segment.id,
    hash('local-diagnostic-input'),
    {
      'bookId': 1,
      'start': source.start,
      'end': source.end,
      'text': source.text,
      'hidden': [
        for (final r in source.hidden) [r.start, r.end],
      ],
    },
    {'synthetic': true},
    {'synthetic': true},
  );
  await store.finishAnalysisOutput(
    output,
    '{"summary":"本地内存诊断材料","facts":[]}',
    '本地内存诊断材料',
    [],
  );
  final menu = await wait(
    (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
  );
  (menu.widget as PopupMenuButton<String>).onSelected!('reports');
  final page = await wait((w) => w is ReportsPage),
      controller = (page.widget as ReportsPage).controller;
  final reportId = await controller.prepare(1, focus: '本地内存诊断数据，不是实际拆书结果');
  final node = (await store.nextReportNode(reportId))!;
  final parsed = {
    'brief': '这是本地生成的诊断报告，不是模型回答。',
    'sections': [
      for (var i = 0; i < 6; i++)
        {
          'heading': '内存诊断栏目 ${i + 1}',
          'body': '这些文字仅用于检查报告布局、中文字体加载、流式文件输出及后台线程释放。' * 15,
          'refs': [1],
          'inferred': true,
        },
    ],
  };
  final profile = const ApiProfile(
    id: 'diagnostic',
    name: '本地诊断，无网络',
    baseUrl: 'https://example.invalid',
    model: 'no-network',
  );
  final now = DateTime.now().toUtc().toIso8601String();
  await store.customStatement(
    "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete',?,?,?,?,?)",
    [
      node.id,
      jsonEncode(parsed),
      jsonEncode(parsed),
      jsonEncode(profile.toJson()),
      now,
      now,
    ],
  );
  await store.customStatement(
    "UPDATE report_nodes SET status='complete' WHERE id=?",
    [node.id],
  );
  await store.setReportStatus(reportId, 'complete');
  final show = await wait(
    (w) =>
        w is TextButton &&
        w.child is Text &&
        (w.child as Text).data == '查看报告与导出',
  );
  (show.widget as TextButton).onPressed!();
  final results = await wait((w) => w is ReportResultsPage);
  await wait(
    (w) =>
        w is TextButton &&
        w.child is Text &&
        (w.child as Text).data == '导出 PDF',
  );
  await sample('report-results');
  final work = Directory('${root.path}/report-export');
  final file = await snapshotReport(
    controller,
    (await store.report(reportId))!,
    work,
    details: true,
    pdf: true,
  );
  final exporter = ReportExportJob();
  await sample('report-export-before');
  var done = false;
  final exporting = exporter
      .run(file, File('${work.path}/memory-report.pdf'), pdf: true)
      .whenComplete(() => done = true);
  final watch = Stopwatch()..start();
  while (!done) {
    await frames(const Duration(milliseconds: 100));
    if (watch.elapsed > const Duration(seconds: 60)) {
      exporter.cancel();
      throw StateError('Report export memory probe timed out');
    }
  }
  final pdf = await exporting;
  await sample('report-export-complete');
  await File('${root.path}/report-memory.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realRequests': 0,
      'generatedModelOutputs': 0,
      'seededMaterialOutputs': 1,
      'seededReportVersions': 1,
      'sourceRange': [source.start, source.end],
      'explicitSyntheticReadRange': [source.start, source.end],
      'reportId': reportId,
      'pdf': pdf.path,
      'pdfBytes': await pdf.length(),
      'pdfSha256': (await sha256.bind(pdf.openRead()).first).toString(),
      'exportElapsedMs': watch.elapsedMilliseconds,
    }),
  );
  Navigator.of(results).pop();
  await frames(const Duration(milliseconds: 500));
  Navigator.of(page).pop();
  await frames(const Duration(milliseconds: 500));
  final ai = AiRepository(store),
      settings = await AiRepository(store).settings(1);
  final answer = await ai.create(
    source,
    profile,
    settings,
    wholeBookChat: true,
    question: '本地内存诊断输入',
  );
  await ai.save(
    answer.update(
      status: 'complete',
      content: '### 本地诊断\n\n${'这段文字只用于检查聊天历史的 Markdown 展开和回收。\n\n' * 50}',
    ),
  );
  final readerMenu = await wait(
    (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
  );
  (readerMenu.widget as PopupMenuButton<String>).onSelected!('bookChat');
  final chat = await wait((w) => w is BookChatPage);
  await sample('book-chat-open');
  final history = await wait((w) => w is IconButton && w.tooltip == '整书聊天历史');
  (history.widget as IconButton).onPressed!();
  final historyPage = await wait((w) => w is ExplanationHistoryPage);
  final tile = await wait((w) => w is ExpansionTile);
  ExpansibleController? expansion;
  void descend(Element element) {
    expansion ??= ExpansibleController.maybeOf(element);
    element.visitChildren(descend);
  }

  tile.visitChildren(descend);
  if (expansion == null) {
    throw StateError('Synthetic chat history cannot expand');
  }
  expansion!.expand();
  await wait((w) => w is AiMarkdown);
  await sample('book-chat-history');
  Navigator.of(historyPage).pop();
  await frames(const Duration(milliseconds: 500));
  Navigator.of(chat).pop();
  await frames(const Duration(milliseconds: 500));
  await sample('report-chat-reader-return');
}
