import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../core/text_blocks.dart';
import '../data/source_matching.dart';

class SourceMatchPage extends StatefulWidget {
  const SourceMatchPage({
    super.key,
    required this.matcher,
    required this.source,
    required this.canUse,
  });
  final SourceMatcher matcher;
  final SourceSelection source;
  final Future<bool> Function(SourceSelection) canUse;
  @override
  State<SourceMatchPage> createState() => _SourceMatchPageState();
}

class _SourceMatchPageState extends State<SourceMatchPage> {
  bool _busy = true, _cancelled = false;
  double? _progress;
  String _error = '';
  SourceMatchResult? _result;
  @override
  void initState() {
    super.initState();
    _match();
  }

  Future<void> _match() async {
    try {
      final result = await widget.matcher.matchCurrent(
        widget.source,
        canUse: widget.canUse,
        cancelled: () => _cancelled || !mounted,
        onProgress: (done, total) {
          if (mounted && total > 0) {
            setState(() => _progress = (done / total).clamp(0, 1));
          }
        },
      );
      if (mounted) setState(() => _result = result);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _cancelled = true;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('核对新版位置')),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text('仅当选文在当前版本中有唯一的完全相同匹配时才提供跳转。旧引用仍保留原文版本，不会被改写，也不会复制已读范围。'),
          const SizedBox(height: 20),
          if (_busy) ...[
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 12),
            const Text('正在本地逐块核对，不请求 AI…'),
            TextButton(
              onPressed: () => setState(() => _cancelled = true),
              child: const Text('取消核对'),
            ),
          ],
          if (_error.isNotEmpty) Text(_error),
          if (_result != null)
            Text(switch (_result!.status) {
              SourceMatchStatus.matched => '已找到唯一匹配，且在新版当前允许查看的范围内。',
              SourceMatchStatus.missing => '新版未找到完全相同的选文，保留旧版出处。',
              SourceMatchStatus.ambiguous =>
                '新版有多处相同选文，无法可靠确定位置。可以回到旧版选取更完整的上下文后重试。',
              SourceMatchStatus.tooShort => '选文过短，请至少选择 16 个原文单位后重试。',
              SourceMatchStatus.unsupported => '此原文暂不支持核对新版位置，可继续查看旧版出处。',
              SourceMatchStatus.filtered => '选文受过滤规则影响，未提供新版位置。旧原文和过滤规则保持原样。',
              SourceMatchStatus.outsideScope =>
                '严格防剧透：新版匹配不在当前允许查看的范围内，未展示该位置。可以继续阅读新版后再核对；旧版出处保留。',
            }),
          const SizedBox(height: 16),
          if (_result?.source != null)
            FilledButton(
              onPressed: () => Navigator.pop(context, _result!.source),
              child: const Text('跳转到新版匹配位置'),
            ),
          if (!_busy)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('保留旧版出处'),
            ),
        ],
      ),
    ),
  );
}
