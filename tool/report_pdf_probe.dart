import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/reports/pdf_export.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    throw ArgumentError('Provide a new PDF output filename');
  }
  final destination = File(args.single);
  if (await destination.exists()) {
    throw StateError('Do not overwrite existing evidence');
  }
  await destination.parent.create(recursive: true);
  final font = await File('assets/fonts/BanduReportSC-Regular.ttf')
      .readAsBytes();
  const scene =
      '银狐沿着河岸走向石桥。他回头确认旅人仍在，才把旧地图展开。地图上的记号只能证明他们知道桥的位置，不能据此推断旅人已经知道目的地。';
  final result = await writeReportPdf(
    destination,
    font,
    const ReportPdfMetadata(
      '小说分析报告',
      '银狐与石桥 · 原创验证样本',
      subtitle: '中文、拉丁文、长段落、出处与分页测试',
    ),
    [
      const ReportPdfSection(
        '阅读范围与证据',
        '这是一份用于验证导出排版的原创报告。AI 整理可能误读，人物动机和伏笔需要与原文核对。当前材料没有包含未读的结局信息。',
        references: ['第一章 · 原文 [12,48)'],
      ),
      ReportPdfSection(
        '人物动机与关系',
        List.filled(45, scene).join('\n\n'),
        inferred: true,
        references: const ['M1 / R1：银狐在桥边等候', 'M2 / R2：旅人展开地图'],
      ),
      const ReportPdfSection(
        '语言与世界观',
        'La mort heureuse 是法语表达的例子。叙述中的种族称谓、人物关系和地名应按出现位置整理，不能把后文揭示的身份提前合并。\n\n本例还检查 é、è、ü、数字 123、括号、标点与行末换行。',
        references: ['第三章 · 原文 [2048,2304)'],
      ),
    ],
  );
  final metadata = {
    'verified': true,
    'path': result.path,
    'pages': result.pages,
    'bytes': result.bytes,
    'fontLoadedOnlyForExport': true,
    'wholeDocumentByteBuffer': false,
    'realApiRequests': 0,
  };
  await File('${destination.path}.json').writeAsString(jsonEncode(metadata));
  stdout.writeln(jsonEncode(metadata));
}
