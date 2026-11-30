import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/session.dart';
import '../core/text_blocks.dart';
import 'explanation_view.dart';
import 'reader_stationery.dart';

class BookChatPage extends StatefulWidget {
  const BookChatPage({
    super.key,
    required this.bookId,
    required this.repository,
    required this.session,
    required this.source,
    required this.canDisplay,
    required this.onDiscuss,
    this.scopeChanges,
    this.onSource,
    this.onIdea,
  });
  final int bookId;
  final AiRepository repository;
  final CompanionSession session;
  final Future<SourceSelection> Function() source;
  final Future<bool> Function(AiExplanation) canDisplay;
  final Future<void> Function(AiExplanation) onDiscuss;
  final Listenable? scopeChanges;
  final ValueChanged<SourceSelection>? onSource;
  final void Function(AiExplanation, String)? onIdea;
  @override
  State<BookChatPage> createState() => _BookChatPageState();
}

class _BookChatPageState extends State<BookChatPage> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _follow = true;
  bool _sending = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    if (_follow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _follow && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final question = _input.text.trim();
    if (_sending || question.isEmpty) return;
    setState(() {
      _sending = true;
      _follow = true;
      _error = null;
    });
    try {
      final source = await widget.source();
      final settings = await widget.repository.settings(widget.bookId);
      await widget.session.chat(source, question, settings);
      if (mounted &&
          _input.text.trim() == question &&
          widget.session.current?.wholeBookChat == true) {
        _input.clear();
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is StateError
              ? error.message
              : '聊天未能启动，请检查本书 API 设置后重试',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _regenerate(AiExplanation value) async {
    try {
      await widget.session.explain(
        value.source,
        await widget.repository.settings(widget.bookId),
        parentId: value.id,
      );
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _history() => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => ExplanationHistoryPage(
        repository: widget.repository,
        bookId: widget.bookId,
        wholeBookChat: true,
        canDisplay: widget.canDisplay,
        scopeChanges: widget.scopeChanges,
        onRegenerate: (v) => unawaited(_regenerate(v)),
        onDiscuss: (v) => unawaited(widget.onDiscuss(v)),
        onSource: widget.onSource,
        onIdea: widget.onIdea,
      ),
    ),
  );
  @override
  Widget build(BuildContext context) {
    final live = widget.session.current;
    final value =
        live?.wholeBookChat == true && live?.source.bookId == widget.bookId
        ? live
        : null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('整书聊天'),
        actions: [
          if (value != null && !_follow)
            IconButton(
              tooltip: '跟随最新输出',
              onPressed: () {
                _follow = true;
                _changed();
              },
              icon: const Icon(Icons.vertical_align_bottom),
            ),
          IconButton(
            tooltip: '整书聊天历史',
            onPressed: _history,
            icon: const Icon(Icons.history),
          ),
          if (widget.session.busy)
            IconButton(
              tooltip: '停止生成',
              onPressed: () => widget.session.stop(),
              icon: const Icon(Icons.stop_circle_outlined),
            ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: NotificationListener<UserScrollNotification>(
              onNotification: (notice) {
                if (notice.depth == 0 &&
                    notice.direction == ScrollDirection.forward &&
                    _follow) {
                  setState(() => _follow = false);
                }
                return false;
              },
              child: ListView(
                controller: _scroll,
                padding: const EdgeInsets.all(20),
                children: [
                  const ReadingSectionTitle('新话题'),
                  Text(
                    '按本书的防剧透和回顾设置查找原文。可以围绕回答继续追问。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _input,
                    minLines: 2,
                    maxLines: 6,
                    maxLength: 2000,
                    decoration: const InputDecoration(
                      labelText: '你的问题',
                      alignLabelWithHint: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.icon(
                      onPressed: _sending || widget.session.busy ? null : _send,
                      icon: const Icon(Icons.arrow_upward, size: 16),
                      label: const Text('开始新话题'),
                    ),
                  ),
                  if (_error != null)
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  if (_sending && value == null)
                    const LinearProgressIndicator(),
                  if (value != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 20),
                      child: ExplanationView(
                        value: value,
                        canDisplay: widget.canDisplay,
                        scopeChanges: widget.scopeChanges,
                        onRegenerate: widget.session.busy
                            ? null
                            : () => unawaited(_regenerate(value)),
                        onDiscuss: () => unawaited(widget.onDiscuss(value)),
                        onSource: widget.onSource,
                        onIdea: widget.onIdea == null
                            ? null
                            : (text) => widget.onIdea!(value, text),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
