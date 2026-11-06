import 'dart:isolate';

import 'package:flutter/material.dart';

import '../core/epub_source.dart';
import '../core/epub_navigation.dart';
import '../core/text_filter_policy.dart';
import '../data/reading_options.dart';
import 'reading_canvas.dart';
import 'window_appearance.dart';

Future<EpubAuxiliaryNote?> _loadNote(
  String path,
  EpubTarget target,
  List<TextFilterRule> rules,
) => Isolate.run(() async {
  final note = await EpubSource.readAuxiliaryNote(path, target);
  if (note == null) return null;
  return EpubAuxiliaryNote(
    TextFilterPolicy(rules).redact(note.text),
    truncated: note.truncated,
  );
});

/// Auxiliary content has no canonical body coordinates. Closing the route
/// returns to the untouched reader; it cannot mark read or dispatch AI.
class EpubNotePage extends StatefulWidget {
  const EpubNotePage({
    super.key,
    required this.path,
    required this.target,
    required this.rules,
    this.options = const ReadingOptions(),
    this.fontSize = 20,
  });
  final String path;
  final EpubTarget target;
  final List<TextFilterRule> rules;
  final ReadingOptions options;
  final double fontSize;
  @override
  State<EpubNotePage> createState() => _EpubNotePageState();
}

class _EpubNotePageState extends State<EpubNotePage> {
  late final _note = _loadNote(
    widget.path,
    widget.target,
    List.unmodifiable(widget.rules),
  );
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.transparent,
    appBar: AppBar(title: const Text('书内注释')),
    body: ReadingCanvas(
      options: widget.options,
      child: FutureBuilder<EpubAuxiliaryNote?>(
        future: _note,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Padding(
              padding: const EdgeInsets.all(24),
              child: Text('注释未展开：${snapshot.error}'),
            );
          }
          final note = snapshot.data;
          if (note == null) {
            return const Center(child: Text('未找到该书内注释，返回后可继续原位置阅读。'));
          }
          return SelectionArea(
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(
                  '附属文档 · 不计入正文已读或 AI 上下文',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: WindowAppearance.of(context).foreground(
                      Color(widget.options.foreground ?? 0xff343c39),
                    ),
                  ),
                ),
                if (note.truncated)
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Text('内容较长，当前显示开头部分。'),
                  ),
                const SizedBox(height: 16),
                Text(
                  note.text.trim().isEmpty ? '此注释为空，或已被本书过滤规则隐藏。' : note.text,
                  style: TextStyle(
                    fontFamily: widget.options.family,
                    fontFamilyFallback: widget.options.fallbacks,
                    fontSize: widget.fontSize,
                    height: widget.options.lineHeight,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}
