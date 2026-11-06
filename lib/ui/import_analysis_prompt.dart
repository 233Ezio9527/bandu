import 'package:flutter/material.dart';

import '../data/reader_store.dart';

/// A dismissible import prompt. Choosing a mode is local configuration only;
/// full parsing still requires estimation, preparation and an explicit start.
class ImportAnalysisPrompt extends StatefulWidget {
  const ImportAnalysisPrompt({
    super.key,
    required this.store,
    required this.book,
    required this.onDismiss,
    required this.onFullSetup,
    this.onReportSetup,
  });
  final ReaderStore store;
  final BookEntry book;
  final VoidCallback onDismiss, onFullSetup;
  final VoidCallback? onReportSetup;

  @override
  State<ImportAnalysisPrompt> createState() => _ImportAnalysisPromptState();
}

class _ImportAnalysisPromptState extends State<ImportAnalysisPrompt> {
  bool _busy = false;
  String? _error;
  String _mode = 'asRead';

  @override
  void initState() {
    super.initState();
    _readMode();
  }

  Future<void> _readMode() async {
    final options = await widget.store.analysisOptions(widget.book.id);
    if (mounted) setState(() => _mode = options.mode);
  }

  Future<void> _choose() async {
    setState(() => _busy = true);
    try {
      final options = await widget.store.analysisOptions(widget.book.id);
      if (!mounted) return;
      var mode = options.mode;
      final selected = await showDialog<String>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (_, change) => AlertDialog(
            title: const Text('选择本书解析方式'),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.book.title),
                    const SizedBox(height: 8),
                    RadioGroup<String>(
                      groupValue: mode,
                      onChanged: (value) => change(() => mode = value!),
                      child: const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          RadioListTile(value: 'none', title: Text('暂不解析')),
                          RadioListTile(
                            value: 'asRead',
                            title: Text('随阅读解析（默认）'),
                            subtitle: Text('手动开始后，仅整理实际已读片段'),
                          ),
                          RadioListTile(
                            value: 'full',
                            title: Text('全文预解析'),
                            subtitle: Text('先离线统计文本和估算 token，再单独确认开始'),
                          ),
                        ],
                      ),
                    ),
                    const Text('保存选择不会请求 AI。严格防剧透继续限制资料的查看和使用范围。'),
                    if (widget.book.kind == 'pdf')
                      const Text('PDF 须先完成本地文字索引；扫描页仅阅读，不做 OCR。'),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, mode),
                child: Text(mode == 'full' ? '保存并查看估算设置' : '保存方式'),
              ),
            ],
          ),
        ),
      );
      if (selected == null || !mounted) return;
      await widget.store.saveAnalysisOptions(
        widget.book.id,
        selected,
        options.focus,
      );
      if (!mounted) return;
      widget.onDismiss();
      if (selected == 'full') widget.onFullSetup();
    } catch (error) {
      if (mounted) setState(() => _error = '解析方式未保存，请重试：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialBanner(
    content: Text(
      _error ??
          switch (_mode) {
            'none' => '导入完成，已选择暂不做 AI 解析；随时可以阅读或修改方式。',
            'full' => '导入完成，已选择全文预解析；先查看 token 估算，单独确认后才会使用 AI。',
            _ => '导入完成。本书默认随阅读解析；先选择方式，手动开始后才会使用 AI。',
          },
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : _choose,
        child: const Text('选择解析方式'),
      ),
      if (_mode == 'full')
        TextButton(
          onPressed: _busy
              ? null
              : () {
                  widget.onDismiss();
                  widget.onFullSetup();
                },
          child: const Text('查看全文估算'),
        ),
      if (widget.onReportSetup != null)
        TextButton(
          onPressed: _busy
              ? null
              : () {
                  widget.onDismiss();
                  widget.onReportSetup!();
                },
          child: const Text('深度报告（可选）'),
        ),
      TextButton(
        onPressed: _busy ? null : widget.onDismiss,
        child: const Text('稍后设置'),
      ),
    ],
  );
}
