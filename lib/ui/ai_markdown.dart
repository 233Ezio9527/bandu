import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import 'copy_text.dart';

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import 'idea_label.dart';

/// Stored answers remain raw Markdown; presentation can change as SSE arrives.
class AiMarkdown extends StatefulWidget {
  const AiMarkdown({super.key, required this.data, this.onIdea});
  final String data;
  final ValueChanged<String>? onIdea;
  @override
  State<AiMarkdown> createState() => _AiMarkdownState();
}

class _AiMarkdownState extends State<AiMarkdown> {
  String _selected = '';
  final _scroll = ScrollController();
  bool _follow = true;

  bool get _long =>
      widget.data.length > 3200 || '\n'.allMatches(widget.data).length >= 48;

  @override
  void didUpdateWidget(covariant AiMarkdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_long && _follow && oldWidget.data != widget.data) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _follow && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _latest() {
    setState(() => _follow = true);
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final styles = MarkdownStyleSheet.fromTheme(Theme.of(context));
    final sheet = styles.copyWith(
      p: styles.p?.copyWith(fontSize: 15, height: 1.65),
      h1: styles.h1?.copyWith(
        fontSize: 24,
        height: 1.4,
        fontWeight: FontWeight.bold,
      ),
      h2: styles.h2?.copyWith(
        fontSize: 21,
        height: 1.4,
        fontWeight: FontWeight.bold,
      ),
      h3: styles.h3?.copyWith(
        fontSize: 18,
        height: 1.4,
        fontWeight: FontWeight.w600,
      ),
      blockSpacing: 12,
      blockquotePadding: const EdgeInsets.all(12),
      blockquoteDecoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(
          alpha: colors.surfaceContainerHighest.a * .5,
        ),
        border: Border(left: BorderSide(color: colors.primary, width: 3)),
      ),
      code: const TextStyle(fontFamily: 'monospace', fontSize: 14),
      tableColumnWidth: const FixedColumnWidth(152),
      tableCellsPadding: const EdgeInsets.all(8),
    );
    // Keep the complete Markdown grammar and raw answer. Only long answers use
    // a bounded, lazy viewport, avoiding layout of every offscreen paragraph.
    // This matters especially inside expanded history cards and comparisons.
    final content = _long
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(child: Text('长回答可在下方区域滚动阅读')),
                  if (!_follow)
                    TextButton(onPressed: _latest, child: const Text('回到回答末尾')),
                ],
              ),
              SizedBox(
                height: (MediaQuery.sizeOf(context).height * .6).clamp(
                  180,
                  560,
                ),
                child: NotificationListener<UserScrollNotification>(
                  onNotification: (notification) {
                    if (notification.depth == 0) {
                      if (notification.direction == ScrollDirection.forward) {
                        if (_follow) setState(() => _follow = false);
                      } else if (notification.metrics.extentAfter < 24 &&
                          !_follow) {
                        setState(() => _follow = true);
                      }
                    }
                    return false;
                  },
                  child: Scrollbar(
                    controller: _scroll,
                    child: Markdown(
                      data: widget.data,
                      controller: _scroll,
                      padding: EdgeInsets.zero,
                      styleSheet: sheet,
                      imageBuilder: _image,
                      onTapLink: _link,
                    ),
                  ),
                ),
              ),
            ],
          )
        : MarkdownBody(
            data: widget.data,
            fitContent: false,
            styleSheet: sheet,
            imageBuilder: _image,
            onTapLink: _link,
          );
    return SelectionArea(
      onSelectionChanged: (value) => _selected = value?.plainText ?? '',
      contextMenuBuilder: (context, state) => AdaptiveTextSelectionToolbar(
        anchors: state.contextMenuAnchors,
        children: [
          ...AdaptiveTextSelectionToolbar.getAdaptiveButtons(
            context,
            state.contextMenuButtonItems,
          ),
          if (widget.onIdea != null && _selected.trim().isNotEmpty)
            TextButton(
              onPressed: () {
                final text = _selected;
                state.hideToolbar();
                widget.onIdea!(text);
              },
              child: const IdeaLabel(),
            ),
        ],
      ),
      child: content,
    );
  }

  // Answers cannot trigger unsolicited image/network/file access.
  Widget _image(Uri uri, String? title, String? alt) =>
      Text('[图片${alt == null || alt.isEmpty ? '' : '：$alt'}]');

  void _link(String text, String? href, String title) async {
    if (href == null) return;
    final success = await copyTextForUser(context, href);
    if (success && mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('链接已复制')));
    }
  }
}
