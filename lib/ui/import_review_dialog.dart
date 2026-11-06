import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../core/chapter_pattern.dart';
import '../core/ingest_worker.dart';
import '../core/text_encoding.dart';
import '../core/text_filter_policy.dart';
import '../data/import_review.dart';
import '../ai/models.dart';
import '../ai/template_preferences.dart';
import 'import_template_settings.dart';
import 'import_ai_settings.dart';

Future<ImportReviewSettings?> showImportBatchSettings(
  BuildContext context,
  List<String> filenames, {
  List<ApiProfile> profiles = const [],
  List<CompanionTemplateEntry> templates = const [],
}) => showDialog<ImportReviewSettings>(
  context: context,
  barrierDismissible: false,
  builder: (_) => ImportBatchSettingsDialog(
    filenames: filenames,
    profiles: profiles,
    templates: templates,
  ),
);

Future<ImportReviewSettings?> showImportReview(
  BuildContext context,
  File original,
  String name,
  ImportReviewSettings defaults, {
  bool Function()? cancelled,
  List<ApiProfile> profiles = const [],
  List<CompanionTemplateEntry> templates = const [],
}) => showDialog<ImportReviewSettings>(
  context: context,
  barrierDismissible: false,
  builder: (_) => ImportReviewDialog(
    file: original,
    name: name,
    defaults: defaults,
    cancelled: cancelled,
    profiles: profiles,
    templates: templates,
  ),
);

class ImportBatchSettingsDialog extends StatefulWidget {
  const ImportBatchSettingsDialog({
    super.key,
    required this.filenames,
    this.profiles = const [],
    this.templates = const [],
  });
  final List<String> filenames;
  final List<ApiProfile> profiles;
  final List<CompanionTemplateEntry> templates;
  @override
  State<ImportBatchSettingsDialog> createState() =>
      _ImportBatchSettingsDialogState();
}

class _ImportBatchSettingsDialogState extends State<ImportBatchSettingsDialog> {
  ImportReviewSettings _settings = const ImportReviewSettings();
  String? _error;
  void _accept() {
    try {
      _settings.validate();
      Navigator.pop(
        context,
        stampImportTemplateSettings(_settings, widget.templates),
      );
    } catch (error) {
      setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text('本批导入设置（${widget.filenames.length} 个文件）'),
    content: SizedBox(
      width: 580,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final name in widget.filenames.take(8))
            Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (widget.filenames.length > 8)
            Text('另有 ${widget.filenames.length - 8} 个文件'),
          const SizedBox(height: 12),
          const Text('这些设置作为本批默认值；逐本预览时可以单独修改。导入不会自动启动 AI。'),
          const SizedBox(height: 12),
          ImportSettingsEditor(
            initial: _settings,
            profiles: widget.profiles,
            templates: widget.templates,
            onChanged: (settings) => setState(() => _settings = settings),
          ),
          CheckboxListTile(
            key: const ValueKey('import-review-each'),
            contentPadding: EdgeInsets.zero,
            title: const Text('逐本预览正文、目录和过滤效果'),
            subtitle: const Text('关闭后使用本批设置直接导入，自动编码与分类仍按各文件识别。'),
            value: _settings.reviewEachFile,
            onChanged: (value) => setState(
              () => _settings = _settings.copyWith(reviewEachFile: value),
            ),
          ),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消本批导入'),
      ),
      FilledButton(
        key: const ValueKey('import-batch-confirm'),
        onPressed: _accept,
        child: const Text('使用本批设置'),
      ),
    ],
  );
}

class ImportReviewDialog extends StatefulWidget {
  const ImportReviewDialog({
    super.key,
    required this.file,
    required this.name,
    this.defaults = const ImportReviewSettings(),
    this.cancelled,
    this.profiles = const [],
    this.templates = const [],
  });
  final File file;
  final String name;
  final ImportReviewSettings defaults;
  final bool Function()? cancelled;
  final List<ApiProfile> profiles;
  final List<CompanionTemplateEntry> templates;
  @override
  State<ImportReviewDialog> createState() => _ImportReviewDialogState();
}

class _ImportReviewDialogState extends State<ImportReviewDialog>
    with WidgetsBindingObserver {
  late ImportReviewSettings _settings = widget.defaults;
  ImportReviewPreview? _preview;
  ImportReviewJob? _job;
  String? _error;
  bool _busy = true,
      _cancelled = false,
      _closeWhenStopped = false,
      _original = false;
  int _entryPage = 0, _previewUnits = 0;
  Timer? _cancellationWatch;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _cancellationWatch = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted && !_cancelled && widget.cancelled?.call() == true) _cancel();
    });
    _load();
  }

  @override
  void dispose() {
    _cancelled = true;
    _cancellationWatch?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _job?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) _cancel();
  }

  Future<void> _load() async {
    if (_job != null) return;
    setState(() {
      _busy = true;
      _error = null;
      _preview = null;
      _entryPage = 0;
      _previewUnits = 0;
    });
    final job = _job = ImportReviewJob();
    try {
      final preview = await job.inspect(
        widget.file,
        widget.name,
        _settings,
        cancelled: () =>
            _cancelled || !mounted || widget.cancelled?.call() == true,
        onProgress: (progress) {
          if (mounted && !_cancelled) {
            setState(() => _previewUnits = progress.units);
          }
        },
      );
      if (mounted && !_cancelled) setState(() => _preview = preview);
    } catch (error) {
      if (error is ImportCancelled && widget.cancelled?.call() == true) {
        _closeWhenStopped = true;
      }
      if (mounted && !_cancelled && error is! ImportCancelled) {
        setState(
          () => _error = error is FormatException
              ? error.message
              : '无法生成预览：$error',
        );
      }
    } finally {
      job.cancel();
      _job = null;
      if (mounted) {
        if (_closeWhenStopped) {
          Navigator.pop(context);
        } else {
          setState(() => _busy = false);
        }
      }
    }
  }

  void _cancel() {
    if (_cancelled) return;
    if (_busy) {
      setState(() {
        _cancelled = true;
        _closeWhenStopped = true;
      });
      _job?.cancel();
    } else {
      _cancelled = true;
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ext = p.extension(widget.name).toLowerCase();
    final preview = _preview;
    final height = MediaQuery.sizeOf(context).height;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(widget.name, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: SizedBox(
          width: 640,
          height: math.min(620, height * .68),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('确认后才创建书籍；原文件保持不变。普通报告独立导入，不沿用原书解析身份，也不会自动请求 AI。'),
                const SizedBox(height: 12),
                ImportSettingsEditor(
                  initial: widget.defaults,
                  profiles: widget.profiles,
                  templates: widget.templates,
                  enabled: !_busy,
                  allowEncoding: ['.txt', '.md'].contains(ext),
                  allowChapters: ['.txt', '.md'].contains(ext),
                  allowFilters: !['.zip', '.cbz'].contains(ext),
                  onChanged: (settings) => setState(() {
                    _settings = settings;
                    _preview = null;
                    _error = null;
                  }),
                ),
                if (ext == '.epub') const Text('EPUB 保留原书内置目录；正文与目录标题可预览过滤效果。'),
                if (_busy) ...[
                  const LinearProgressIndicator(),
                  Text(
                    _cancelled
                        ? '正在取消预览，等待当前处理结束…'
                        : _previewUnits > 0
                        ? '已检查 $_previewUnits 个原文单元，正在校验正文与目录…'
                        : '正在校验正文与目录…',
                    key: const ValueKey('import-preview-progress'),
                  ),
                ],
                if (_error != null)
                  Text(
                    _error!,
                    key: const ValueKey('import-review-error'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                if (!_busy && preview == null) const Text('设置已改变，请重新预览后再确认。'),
                if (preview != null) ...[
                  const Divider(),
                  Text(
                    '分类：${importContentTypeLabel(preview.resolvedContentType)}${preview.resolvedEncoding == null ? '' : ' · ${preview.resolvedEncoding!.label}'}',
                    key: const ValueKey('import-resolved-type'),
                  ),
                  Text(
                    '${preview.bytes} 字节${preview.totalUnits == null ? '' : ' · ${preview.totalUnits} 个原文单元'} · ${preview.totalEntries} ${preview.kind == 'text' ? '个章节／分段' : '页'}',
                  ),
                  if (preview.notice.isNotEmpty) Text(preview.notice),
                  if (preview.firstPagePng != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Image.memory(
                        preview.firstPagePng!,
                        height: 180,
                        fit: BoxFit.contain,
                        cacheWidth: 420,
                        key: const ValueKey('import-first-page'),
                      ),
                    ),
                  if (preview.kind != 'comic') ...[
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(value: false, label: Text('过滤后正文')),
                        ButtonSegment(value: true, label: Text('原始正文')),
                      ],
                      selected: {_original},
                      onSelectionChanged: (values) =>
                          setState(() => _original = values.single),
                    ),
                    SizedBox(
                      height: math.min(200, height * .25),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          (_original ? preview.rawText : preview.filteredText)
                                  .isEmpty
                              ? '（没有可显示文字）'
                              : _original
                              ? preview.rawText
                              : preview.filteredText,
                          key: const ValueKey('import-body-preview'),
                          style: const TextStyle(height: 1.5),
                        ),
                      ),
                    ),
                    Text(
                      '正文最多显示前 32768 个原文单元；本段过滤隐藏 ${preview.hiddenPreviewUnits} 个单元${preview.previewTruncated ? '，后文未在此显示' : ''}。原文坐标不改变。',
                    ),
                  ],
                  const SizedBox(height: 10),
                  Text(
                    preview.kind == 'text'
                        ? '目录预览（前 ${preview.entries.length} / ${preview.totalEntries} 项）'
                        : '页目录（前 ${preview.entries.length} / ${preview.totalEntries} 页）',
                  ),
                  for (final entry
                      in preview.entries.skip(_entryPage * 10).take(10))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Text(
                        '${entry.title.isEmpty ? '（标题已过滤）' : entry.title}${entry.start == null ? '' : '  [${entry.start}, ${entry.end})'}',
                        key: ValueKey(
                          'import-chapter-${entry.start ?? entry.title}',
                        ),
                      ),
                    ),
                  if (preview.entries.length > 10)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          tooltip: '上一页目录',
                          onPressed: _entryPage > 0
                              ? () => setState(() => _entryPage--)
                              : null,
                          icon: const Icon(Icons.chevron_left),
                        ),
                        Text(
                          '${_entryPage + 1} / ${(preview.entries.length / 10).ceil()}',
                        ),
                        IconButton(
                          tooltip: '下一页目录',
                          onPressed:
                              (_entryPage + 1) * 10 < preview.entries.length
                              ? () => setState(() => _entryPage++)
                              : null,
                          icon: const Icon(Icons.chevron_right),
                        ),
                      ],
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: _cancel, child: const Text('跳过此文件')),
          OutlinedButton(
            key: const ValueKey('import-preview-refresh'),
            onPressed: _busy ? null : _load,
            child: const Text('重新预览'),
          ),
          FilledButton(
            key: const ValueKey('import-review-confirm'),
            onPressed: _busy || preview == null
                ? null
                : () => Navigator.pop(
                    context,
                    stampImportTemplateSettings(_settings, widget.templates),
                  ),
            child: const Text('确认导入'),
          ),
        ],
      ),
    );
  }
}

class ImportSettingsEditor extends StatefulWidget {
  const ImportSettingsEditor({
    super.key,
    required this.initial,
    required this.onChanged,
    this.enabled = true,
    this.allowEncoding = true,
    this.allowFilters = true,
    this.allowChapters = true,
    this.profiles = const [],
    this.templates = const [],
  });
  final ImportReviewSettings initial;
  final ValueChanged<ImportReviewSettings> onChanged;
  final bool enabled, allowEncoding, allowFilters, allowChapters;
  final List<ApiProfile> profiles;
  final List<CompanionTemplateEntry> templates;
  @override
  State<ImportSettingsEditor> createState() => _ImportSettingsEditorState();
}

class _ImportSettingsEditorState extends State<ImportSettingsEditor> {
  late ImportReviewSettings _settings = widget.initial;
  late final _filters = TextEditingController(
    text: widget.initial.filterRules.map((r) => r.text).join('\n'),
  );
  late final _pattern = TextEditingController(
    text: widget.initial.chapterPreferences.pattern,
  );
  late bool _caseSensitive =
      widget.initial.filterRules.firstOrNull?.caseSensitive ?? true;
  late bool _ignoreWhitespace =
      widget.initial.filterRules.firstOrNull?.ignoreWhitespace ?? true;
  @override
  void dispose() {
    _filters.dispose();
    _pattern.dispose();
    super.dispose();
  }

  void _changed(ImportReviewSettings settings) {
    setState(() => _settings = settings);
    widget.onChanged(settings);
  }

  void _filterChanged() {
    final rules = [
      for (final line in _filters.text.split('\n'))
        if (line.trim().isNotEmpty)
          TextFilterRule(
            line,
            caseSensitive: _caseSensitive,
            ignoreWhitespace: _ignoreWhitespace,
          ),
    ];
    _changed(_settings.copyWith(filterRules: rules, overrideFilters: true));
  }

  void _chapterChanged({
    String? pattern,
    bool? caseSensitive,
    int? segmentUnits,
  }) {
    final previous = _settings.chapterPreferences;
    _changed(
      _settings.copyWith(
        chapterPreferences: ChapterRulePreferences(
          pattern: pattern ?? previous.pattern,
          caseSensitive: caseSensitive ?? previous.caseSensitive,
          segmentUnits: segmentUnits ?? previous.segmentUnits,
          examples: previous.examples,
        ),
        overrideChapters: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      DropdownButtonFormField<String?>(
        key: const ValueKey('import-content-type'),
        initialValue: _settings.contentType,
        isExpanded: true,
        decoration: const InputDecoration(
          labelText: '内容分类',
          border: OutlineInputBorder(),
        ),
        items: [
          DropdownMenuItem(
            value: null,
            child: Text(
              _settings.inheritedContentType == null
                  ? '自动识别'
                  : '自动（沿用 ${importContentTypeLabel(_settings.inheritedContentType!)}）',
            ),
          ),
          const DropdownMenuItem(value: 'novel', child: Text('小说')),
          const DropdownMenuItem(value: 'comic', child: Text('漫画')),
          const DropdownMenuItem(value: 'report', child: Text('独立报告')),
        ],
        onChanged: widget.enabled
            ? (value) => _changed(
                _settings.copyWith(
                  contentType: value,
                  useAutomaticType: value == null,
                ),
              )
            : null,
      ),
      const SizedBox(height: 10),
      ImportTemplateSettingsEditor(
        settings: _settings,
        templates: widget.templates,
        enabled: widget.enabled,
        onChanged: _changed,
      ),
      const SizedBox(height: 10),
      ImportAiSettingsEditor(
        key: ValueKey(
          'import-ai-${_effectiveAi.analysisMode}-${_effectiveAi.profileId}-${_effectiveAi.overrideAi}',
        ),
        settings: _effectiveAi,
        profiles: widget.profiles,
        enabled: widget.enabled,
        onChanged: _changed,
      ),
      const SizedBox(height: 10),
      if (widget.allowEncoding) ...[
        DropdownButtonFormField<TextEncoding?>(
          key: const ValueKey('import-encoding'),
          initialValue: _settings.encoding,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: '文本编码',
            border: OutlineInputBorder(),
          ),
          items: [
            const DropdownMenuItem(value: null, child: Text('自动识别')),
            for (final encoding in TextEncoding.values)
              DropdownMenuItem(value: encoding, child: Text(encoding.label)),
          ],
          onChanged: widget.enabled
              ? (value) => _changed(
                  _settings.copyWith(
                    encoding: value,
                    useAutomaticEncoding: value == null,
                  ),
                )
              : null,
        ),
        const SizedBox(height: 10),
      ],
      if (widget.allowFilters)
        ExpansionTile(
          title: Text('文字过滤（${_settings.filterRules.length} 条）'),
          children: [
            TextField(
              key: const ValueKey('import-filter-rules'),
              controller: _filters,
              enabled: widget.enabled,
              minLines: 2,
              maxLines: 5,
              maxLength: 16384,
              decoration: const InputDecoration(
                labelText: '本次规则，每行一条文字',
                helperText: '只匹配文字，不使用正则；不编辑时保留已有规则状态。',
              ),
              onChanged: (_) => _filterChanged(),
            ),
            Wrap(
              children: [
                FilterChip(
                  label: const Text('区分大小写'),
                  selected: _caseSensitive,
                  onSelected: widget.enabled
                      ? (value) {
                          setState(() => _caseSensitive = value);
                          _filterChanged();
                        }
                      : null,
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: const Text('忽略空白差异'),
                  selected: _ignoreWhitespace,
                  onSelected: widget.enabled
                      ? (value) {
                          setState(() => _ignoreWhitespace = value);
                          _filterChanged();
                        }
                      : null,
                ),
              ],
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('使用本次规则覆盖来源原有过滤'),
              subtitle: const Text('更新原书时默认沿用原有规则；勾选并留空可明确清除规则。'),
              value: _settings.overrideFilters,
              onChanged: widget.enabled
                  ? (value) =>
                        _changed(_settings.copyWith(overrideFilters: value))
                  : null,
            ),
          ],
        ),
      if (widget.allowChapters)
        ExpansionTile(
          title: const Text('目录与自动分段'),
          children: [
            TextField(
              key: const ValueKey('import-chapter-pattern'),
              controller: _pattern,
              enabled: widget.enabled,
              maxLength: 512,
              decoration: const InputDecoration(labelText: '整行章节标题正则'),
              onChanged: (value) => _chapterChanged(pattern: value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('标题规则区分大小写'),
              value: _settings.chapterPreferences.caseSensitive,
              onChanged: widget.enabled
                  ? (value) => _chapterChanged(caseSensitive: value)
                  : null,
            ),
            DropdownButtonFormField<int>(
              key: const ValueKey('import-segment-units'),
              initialValue: _settings.chapterPreferences.segmentUnits,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '未发现标题时的自动分段长度'),
              items: [
                for (final units in ({
                  1000,
                  3000,
                  5000,
                  10000,
                  50000,
                  _settings.chapterPreferences.segmentUnits,
                }.toList()..sort()))
                  DropdownMenuItem(value: units, child: Text('$units 个原文单元')),
              ],
              onChanged: widget.enabled
                  ? (value) => _chapterChanged(segmentUnits: value)
                  : null,
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('使用本次目录规则覆盖来源原有设置'),
              value: _settings.overrideChapters,
              onChanged: widget.enabled
                  ? (value) =>
                        _changed(_settings.copyWith(overrideChapters: value))
                  : null,
            ),
          ],
        ),
    ],
  );

  ImportReviewSettings get _effectiveAi {
    final selected = importTemplateSelection(_settings, widget.templates);
    final fields = _settings.templateFields ?? selected?.fields;
    return selected != null &&
            !_settings.overrideAi &&
            fields?.contains(TemplateField.analysisMode) == true
        ? _settings.copyWith(analysisMode: selected.analysisMode)
        : _settings;
  }
}
