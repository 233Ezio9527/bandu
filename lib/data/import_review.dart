import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import '../core/chapter_pattern.dart';
import '../core/chapter_segments.dart';
import '../core/comic_source.dart';
import '../core/ingest_worker.dart';
import '../core/text_encoding.dart';
import '../core/text_filter_policy.dart';
import '../ai/template_preferences.dart';

const importPreviewUnits = 32768;
const importPreviewEntries = 30;

class ImportReviewSettings {
  const ImportReviewSettings({
    this.contentType,
    this.encoding,
    this.filterRules = const [],
    this.chapterPreferences = const ChapterRulePreferences(),
    this.reviewEachFile = true,
    this.overrideFilters = false,
    this.overrideChapters = false,
    this.inheritedContentType,
    this.profileId,
    this.analysisMode = 'asRead',
    this.overrideAi = false,
    this.templateName,
    this.templateFields,
    this.templateStamp,
  });
  final String? contentType, inheritedContentType;
  final TextEncoding? encoding;
  final List<TextFilterRule> filterRules;
  final ChapterRulePreferences chapterPreferences;
  final bool reviewEachFile, overrideFilters, overrideChapters;
  final String? profileId;
  final String analysisMode;
  final bool overrideAi;

  /// null: new-book default/update inheritance; empty: explicitly no template.
  final String? templateName;
  final Set<TemplateField>? templateFields;

  /// The exact displayed preference snapshot, never persisted in the book.
  final String? templateStamp;
  void validate() {
    if (templateStamp != null &&
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(templateStamp!)) {
      throw const FormatException('模板预览标识无效');
    }
    if (templateName != null &&
        (templateName!.length > 40 ||
            templateName!.contains(RegExp(r'[\x00-\x1f]')))) {
      throw const FormatException('导入模板名称无效');
    }
    if (templateFields?.isEmpty == true) {
      throw const FormatException('请选择至少一个模板字段，或选择不套用模板');
    }
    if (!['none', 'asRead', 'full'].contains(analysisMode) ||
        profileId != null &&
            (profileId!.trim().isEmpty || profileId!.length > 128)) {
      throw const FormatException('导入 API 或解析方式无效');
    }
    if (contentType != null &&
            !['novel', 'comic', 'report'].contains(contentType) ||
        inheritedContentType != null &&
            !['novel', 'comic', 'report'].contains(inheritedContentType)) {
      throw const FormatException('内容分类无效');
    }
    TextFilterPolicy(filterRules);
    chapterPreferences.validate();
  }

  ImportReviewSettings copyWith({
    String? contentType,
    bool useAutomaticType = false,
    TextEncoding? encoding,
    bool useAutomaticEncoding = false,
    List<TextFilterRule>? filterRules,
    ChapterRulePreferences? chapterPreferences,
    bool? reviewEachFile,
    bool? overrideFilters,
    bool? overrideChapters,
    String? inheritedContentType,
    String? profileId,
    bool useDefaultProfile = false,
    String? analysisMode,
    bool? overrideAi,
    String? templateName,
    bool useDefaultTemplate = false,
    Set<TemplateField>? templateFields,
    bool resetTemplateFields = false,
    String? templateStamp,
    bool clearTemplateStamp = false,
  }) => ImportReviewSettings(
    contentType: useAutomaticType ? null : contentType ?? this.contentType,
    encoding: useAutomaticEncoding ? null : encoding ?? this.encoding,
    filterRules: filterRules ?? this.filterRules,
    chapterPreferences: chapterPreferences ?? this.chapterPreferences,
    reviewEachFile: reviewEachFile ?? this.reviewEachFile,
    overrideFilters: overrideFilters ?? this.overrideFilters,
    overrideChapters: overrideChapters ?? this.overrideChapters,
    inheritedContentType: inheritedContentType ?? this.inheritedContentType,
    profileId: useDefaultProfile ? null : profileId ?? this.profileId,
    analysisMode: analysisMode ?? this.analysisMode,
    overrideAi: overrideAi ?? this.overrideAi,
    templateName: useDefaultTemplate ? null : templateName ?? this.templateName,
    templateFields: resetTemplateFields
        ? null
        : templateFields ?? this.templateFields,
    templateStamp:
        clearTemplateStamp ||
            useDefaultTemplate ||
            templateName != null && templateName != this.templateName
        ? templateStamp
        : templateStamp ?? this.templateStamp,
  );
}

class ImportPreviewEntry {
  const ImportPreviewEntry(this.title, {this.start, this.end, this.path = ''});
  final String title, path;
  final int? start, end;
}

class ImportReviewPreview {
  const ImportReviewPreview({
    required this.settings,
    required this.kind,
    required this.resolvedContentType,
    required this.rawText,
    required this.filteredText,
    required this.totalEntries,
    required this.entries,
    required this.bytes,
    this.resolvedEncoding,
    this.totalUnits,
    this.firstPagePng,
    this.notice = '',
    this.hiddenPreviewUnits = 0,
    this.previewTruncated = false,
  });
  final ImportReviewSettings settings;
  final String kind, resolvedContentType, rawText, filteredText, notice;
  final TextEncoding? resolvedEncoding;
  final int totalEntries, bytes, hiddenPreviewUnits;
  final int? totalUnits;
  final List<ImportPreviewEntry> entries;
  final Uint8List? firstPagePng;
  final bool previewTruncated;
}

String importContentTypeLabel(String type) => switch (type) {
  'comic' => '漫画',
  'report' => '独立报告',
  _ => '小说',
};

/// Recognition only proposes a default. It never changes source bytes or binds
/// an ordinary exported report back to the source novel or its AI history.
Future<bool> isOrdinaryBanduReport(
  File file,
  String name, {
  TextEncoding? encoding,
}) async {
  final ext = p.extension(name).toLowerCase();
  if (ext == '.md') {
    final preview = await previewTextEncoding(file, encoding: encoding);
    final text = preview.text;
    return (text.startsWith('# 深度拆书报告\n') &&
            text.contains('普通导出重新导入后是独立报告。')) ||
        (text.startsWith('# 灵感导出\n') && text.contains('原始点子与 AI 讨论分别保留。'));
  }
  if (ext != '.pdf') return false;
  final input = await file.open();
  try {
    final length = await input.length();
    final begin = await input.read(math.min(length, 65536));
    if (length > 65536) {
      await input.setPosition(math.max(65536, length - 65536));
    }
    final tail = length > 65536 ? await input.read(65536) : const <int>[];
    for (final bytes in [begin, tail]) {
      final text = latin1.decode(bytes);
      for (final match in RegExp(
        r'/Creator\s*(?:<([0-9A-Fa-f\s]{2,2048})>|\(((?:\\.|[^\\)]){1,2048})\))',
      ).allMatches(text)) {
        final hex = match[1];
        String value;
        if (hex != null) {
          final raw = hex.replaceAll(RegExp(r'\s'), '');
          if (raw.length.isOdd) continue;
          final data = [
            for (var i = 0; i < raw.length; i += 2)
              int.parse(raw.substring(i, i + 2), radix: 16),
          ];
          value = _pdfString(data);
        } else {
          final raw = match[2]!;
          final data = <int>[];
          for (var i = 0; i < raw.length; i++) {
            if (raw.codeUnitAt(i) != 92) {
              data.add(raw.codeUnitAt(i));
              continue;
            }
            if (++i >= raw.length) break;
            final c = raw.codeUnitAt(i);
            if (c >= 48 && c <= 55) {
              var octal = String.fromCharCode(c);
              for (var n = 0; n < 2 && i + 1 < raw.length; n++) {
                final next = raw.codeUnitAt(i + 1);
                if (next < 48 || next > 55) break;
                octal += raw[++i];
              }
              data.add(int.parse(octal, radix: 8));
            } else {
              data.add(switch (c) {
                110 => 10,
                114 => 13,
                116 => 9,
                _ => c,
              });
            }
          }
          value = _pdfString(data);
        }
        if (value == '伴读 · 结构化报告导出') return true;
      }
    }
    return false;
  } finally {
    await input.close();
  }
}

String _pdfString(List<int> bytes) {
  if (bytes.length >= 2 && bytes[0] == 254 && bytes[1] == 255) {
    return String.fromCharCodes([
      for (var i = 2; i + 1 < bytes.length; i += 2)
        bytes[i] * 256 + bytes[i + 1],
    ]);
  }
  return latin1.decode(bytes);
}

Future<ImportReviewSettings> resolveImportReviewSettings(
  File file,
  String name,
  ImportReviewSettings input,
) async {
  input.validate();
  var encoding = input.encoding;
  if (['.txt', '.md'].contains(p.extension(name).toLowerCase())) {
    encoding = (await previewTextEncoding(file, encoding: encoding)).encoding;
  }
  // Preserve the nullable automatic classification in the caller's settings.
  return input.copyWith(encoding: encoding);
}

Future<String> resolveImportContentType(
  File file,
  String name,
  ImportReviewSettings input,
) async {
  input.validate();
  return input.contentType ??
      input.inheritedContentType ??
      (['.zip', '.cbz'].contains(p.extension(name).toLowerCase())
          ? 'comic'
          : await isOrdinaryBanduReport(file, name, encoding: input.encoding)
          ? 'report'
          : 'novel');
}

String _prefix(String text, int limit) {
  var end = math.min(text.length, limit);
  if (end > 0 &&
      text.codeUnitAt(end - 1) >= 0xd800 &&
      text.codeUnitAt(end - 1) <= 0xdbff) {
    end--;
  }
  return text.substring(0, end);
}

/// The canonical formatter only removes/collapses whitespace; source order of
/// non-whitespace units is unchanged. Four raw context units settle its
/// single-character vertical-LF and trailing-space decisions. End at the last
/// earlier non-whitespace unit, so a truncated last line cannot move preview
/// coordinates. This deliberately shortens unusual whitespace-dense pages.
String stablePdfPreviewPrefix(PdfPageTextPreview source, String formatted) {
  if (!source.truncated) return formatted;
  final whitespace = RegExp(r'\s', unicode: true);
  final stable = _prefix(
    source.raw.fullText,
    math.max(0, source.raw.fullText.length - 4),
  );
  var units = 0;
  for (var i = 0; i < stable.length; i++) {
    if (!whitespace.hasMatch(stable[i])) units++;
  }
  if (units == 0) return '';
  for (var i = 0; i < formatted.length; i++) {
    if (!whitespace.hasMatch(formatted[i]) && --units == 0) {
      return _prefix(formatted, i + 1);
    }
  }
  throw const FormatException('PDF 预览文字与原文坐标不一致');
}

class ImportReviewJob {
  IngestJob? _ingest;
  ChapterPatternWorker? _pattern;
  PdfPageRenderCancellationToken? _render;
  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    _ingest?.cancel();
    _pattern?.close();
    _render?.cancel();
  }

  void _check(bool Function()? cancelled) {
    if (_cancelled || cancelled?.call() == true) throw ImportCancelled();
  }

  Future<ImportReviewPreview> inspect(
    File file,
    String name,
    ImportReviewSettings defaults, {
    bool Function()? cancelled,
    void Function(ImportProgress)? onProgress,
  }) async {
    _check(cancelled);
    defaults.validate();
    final resolved = await resolveImportReviewSettings(file, name, defaults);
    _check(cancelled);
    final type = await resolveImportContentType(file, name, resolved);
    _check(cancelled);
    final ext = p.extension(name).toLowerCase();
    final kind = ext == '.pdf'
        ? 'pdf'
        : ['.cbz', '.zip'].contains(ext)
        ? 'comic'
        : 'text';
    final policy = TextFilterPolicy(defaults.filterRules);
    final maximum = importPreviewUnits + policy.maxLength;
    String raw = '';
    var previewLimit = importPreviewUnits;
    int entries = 0;
    int? totalUnits;
    var truncated = false;
    String notice = '';
    Uint8List? image;
    final previewEntries = <ImportPreviewEntry>[];
    if (kind == 'text') {
      final lines = ChapterLines(), headings = <List<Object>>[];
      final segments = AutomaticChapterSegments(
        targetUnits: defaults.chapterPreferences.segmentUnits,
      );
      var headingCount = 0;
      final epub = ext == '.epub';
      final pattern = epub ? null : ChapterPatternWorker();
      _pattern = pattern;
      if (pattern != null) {
        await pattern.start(
          defaults.chapterPreferences.pattern,
          caseSensitive: defaults.chapterPreferences.caseSensitive,
        );
      }
      Future<void> accept(List<List<Object>> candidates) async {
        if (pattern == null || candidates.isEmpty) return;
        final matches = await pattern.match(candidates);
        headingCount += matches.length;
        if (headingCount > 20000) {
          throw const FormatException('标题超过 20000 个，请收紧目录规则');
        }
        for (final match in matches) {
          if (headings.length <= importPreviewEntries) headings.add(match);
        }
      }

      final worker = _ingest = IngestJob();
      try {
        final progress = await worker.run(
          file.path,
          (blocks) async {
            _check(cancelled);
            for (final block in blocks) {
              if (block.start < maximum) {
                raw += block.text.substring(
                  0,
                  math.min(block.text.length, maximum - block.start),
                );
              }
              if (!epub) {
                if (headingCount == 0) segments.add(block.start, block.text);
                await accept(lines.add(block.start, block.text));
              }
            }
          },
          (progress) {
            _check(cancelled);
            onProgress?.call(progress);
          },
          encoding: resolved.encoding ?? TextEncoding.utf8,
          onChapters: epub
              ? (chapters) async {
                  entries = chapters.length;
                  for (final chapter in chapters.take(importPreviewEntries)) {
                    previewEntries.add(
                      ImportPreviewEntry(
                        policy.redact(chapter.title),
                        start: chapter.start,
                        end: chapter.end,
                        path: chapter.path,
                      ),
                    );
                  }
                }
              : null,
        );
        totalUnits = progress.units;
        if (!epub) {
          await accept(lines.finish());
          if (headingCount == 0) {
            if (defaults.chapterPreferences.pattern != defaultChapterPattern) {
              throw const FormatException('此目录规则没有匹配到标题，请调整后再导入');
            }
            segments.finish();
            if (segments.exceedsLimit) {
              throw const FormatException('自动分段超过 20000 个，请增大分段长度');
            }
            final starts = segments.starts;
            entries = starts.length;
            for (var i = 0; i < math.min(entries, importPreviewEntries); i++) {
              previewEntries.add(
                ImportPreviewEntry(
                  entries == 1 ? '正文' : '自动分段 ${i + 1}',
                  start: starts[i],
                  end: i + 1 < starts.length ? starts[i + 1] : totalUnits,
                ),
              );
            }
          } else {
            final preface = (headings.first[0] as int) > 0;
            entries = headingCount + (preface ? 1 : 0);
            if (preface) {
              previewEntries.add(
                ImportPreviewEntry(
                  '前言',
                  start: 0,
                  end: headings.first[0] as int,
                ),
              );
            }
            for (
              var i = 0;
              i < headings.length &&
                  previewEntries.length < importPreviewEntries;
              i++
            ) {
              previewEntries.add(
                ImportPreviewEntry(
                  policy.redact(headings[i][1] as String),
                  start: headings[i][0] as int,
                  end: i + 1 < headings.length
                      ? headings[i + 1][0] as int
                      : totalUnits,
                ),
              );
            }
          }
        }
        truncated = totalUnits > importPreviewUnits;
      } finally {
        pattern?.close();
        _pattern = null;
        _ingest = null;
      }
    } else if (kind == 'comic') {
      final pages = await indexComicArchive(file.path);
      _check(cancelled);
      entries = pages.length;
      previewEntries.addAll([
        for (final page in pages.take(importPreviewEntries))
          ImportPreviewEntry(
            '第 ${page.ordinal + 1} 页 · ${page.name}',
            path: page.name,
          ),
      ]);
      final temporary = await Directory.systemTemp.createTemp(
        'bandu-import-review-',
      );
      try {
        final target = File(
          p.join(temporary.path, 'page${p.posix.extension(pages.first.name)}'),
        );
        await extractComicPageInWorker(file.path, pages.first, target.path);
        _check(cancelled);
        image = await _thumbnail(await target.readAsBytes());
      } finally {
        if (!temporary.absolute.parent.path.startsWith(
              Directory.systemTemp.absolute.path,
            ) ||
            !p.basename(temporary.path).startsWith('bandu-import-review-')) {
          throw StateError('Unexpected preview directory');
        }
        await temporary.delete(recursive: true);
      }
      notice = '按自然页码顺序预览；只解压首页缩略图，不执行漫画 AI。';
    } else {
      await pdfrxFlutterInitialize();
      _check(cancelled);
      final document = await PdfDocument.openFile(
        file.path,
        useProgressiveLoading: true,
      );
      try {
        _check(cancelled);
        if (document.pages.isEmpty) throw const FormatException('PDF 没有可阅读的页面');
        entries = document.pages.length;
        previewEntries.addAll([
          for (var i = 0; i < math.min(entries, importPreviewEntries); i++)
            ImportPreviewEntry('第 ${i + 1} 页'),
        ]);
        final page = document.pages.first;
        final text = await page.loadTextPreview(
          maxUnits: importPreviewUnits,
          contextUnits: math.max(4, policy.maxLength),
        );
        _check(cancelled);
        if (text != null) {
          final formatted = await PdfTextFormatter.loadStructuredText(
            page,
            pageNumberOverride: 1,
            rawTextOverride: text.raw,
          );
          raw = stablePdfPreviewPrefix(text, formatted.fullText);
          if (text.truncated) {
            previewLimit = math.min(
              importPreviewUnits,
              math.max(0, raw.length - policy.maxLength),
            );
          }
          truncated =
              text.truncated || formatted.fullText.length > importPreviewUnits;
        }
        final scale = 420 / math.max(page.width, page.height);
        _render = page.createCancellationToken();
        final raster = await page.render(
          fullWidth: math.max(1, page.width * scale),
          fullHeight: math.max(1, page.height * scale),
          cancellationToken: _render,
        );
        try {
          _check(cancelled);
          if (raster != null) {
            final decoded = await raster.createImage();
            try {
              image = (await decoded.toByteData(format: ui.ImageByteFormat.png))
                  ?.buffer
                  .asUint8List();
            } finally {
              decoded.dispose();
            }
          }
        } finally {
          raster?.dispose();
          _render = null;
        }
        notice = raw.trim().isEmpty
            ? '首页没有可提取的文字；仅显示首页图片，不执行 OCR。'
            : previewLimit == 0
            ? '首页文字和过滤上下文超出预览范围；显示首页图片，可调整规则后重新预览，不执行 OCR。'
            : '仅预览首页最多 32768 个文字单元及过滤效果，不执行 OCR。';
      } finally {
        await document.dispose();
      }
    }
    _check(cancelled);
    raw = _prefix(raw, maximum);
    final prefix = _prefix(raw, previewLimit);
    final hidden = policy.hidden(raw);
    final filtered = removeHidden(prefix, 0, hidden);
    return ImportReviewPreview(
      settings: defaults,
      kind: kind,
      resolvedContentType: type,
      rawText: prefix,
      filteredText: filtered,
      totalEntries: entries,
      entries: List.unmodifiable(previewEntries),
      totalUnits: totalUnits,
      bytes: await file.length(),
      resolvedEncoding: resolved.encoding,
      firstPagePng: image,
      notice: notice,
      hiddenPreviewUnits: prefix.length - filtered.length,
      previewTruncated: truncated,
    );
  }
}

Future<Uint8List> _thumbnail(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width * descriptor.height > 40000000) {
      throw const FormatException('首页图片超过4000万像素，不能生成导入缩略图');
    }
    final scale = math.min(
      1.0,
      420 / math.max(descriptor.width, descriptor.height),
    );
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    final frame = await codec.getNextFrame();
    try {
      return (await frame.image.toByteData(format: ui.ImageByteFormat.png))!
          .buffer
          .asUint8List();
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}
