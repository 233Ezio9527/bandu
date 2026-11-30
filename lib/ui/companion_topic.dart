import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/session.dart';
import 'explanation_view.dart';
import '../core/draft_write_queue.dart';
import '../core/text_blocks.dart';

class CompanionTopicPage extends StatefulWidget {
  const CompanionTopicPage({
    super.key,
    required this.repository,
    required this.session,
    required this.initial,
    this.onSource,
    this.onIdea,
    this.scopeKey,
    this.canDisplay,
    this.scopeChanges,
  });
  final AiRepository repository;
  final CompanionSession session;
  final AiExplanation initial;
  final ValueChanged<SourceSelection>? onSource;
  final void Function(AiExplanation, String)? onIdea;
  final Object? scopeKey;
  final Future<bool> Function(AiExplanation)? canDisplay;
  final Listenable? scopeChanges;
  @override
  State<CompanionTopicPage> createState() => _CompanionTopicPageState();
}

class _CompanionTopicPageState extends State<CompanionTopicPage> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  late AiExplanation _selected = widget.initial;
  List<AiExplanation> _path = [];
  String? _error;
  String _revision = '';
  bool _sending = false, _follow = true, _edited = false;
  int _loadToken = 0;
  int? _regeneratingParent;
  Timer? _draftTimer;
  bool _draftRestored = false;
  int _draftEpoch = 0;
  late AiRepository _draftRepository = widget.repository;
  late int _draftTopic = widget.initial.topic;
  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    unawaited(_load());
    unawaited(_restoreDraft());
  }

  Future<void> _restoreDraft() async {
    final repository = _draftRepository,
        topic = _draftTopic,
        epoch = _draftEpoch;
    try {
      final value = await DraftIoQueue.run(
        repository.store,
        'ai:$topic',
        () => repository.draft(topic),
      );
      if (!mounted || epoch != _draftEpoch) return;
      _draftRestored = true;
      if (!_edited) _input.text = value;
    } catch (_) {
      if (mounted && epoch == _draftEpoch) setState(() => _error = '草稿读取失败');
    }
  }

  Future<void> _saveDraft(String value) async {
    // An untouched empty controller is not evidence of an empty saved draft.
    // Explicit typing/clearing remains an intentional edit even during a read
    // failure; a successful late read cannot replace that input.
    if (!_draftRestored && !_edited) return;
    final repository = _draftRepository,
        topic = _draftTopic,
        epoch = _draftEpoch;
    try {
      await DraftIoQueue.run(
        repository.store,
        'ai:$topic',
        () => repository.saveDraft(topic, value),
      );
    } catch (_) {
      if (mounted && epoch == _draftEpoch) {
        setState(() => _error = '草稿保存失败，请先复制输入内容');
      }
    }
  }

  void _inputChanged(String value) {
    _edited = true;
    _draftTimer?.cancel();
    _draftTimer = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(_saveDraft(value)),
    );
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    try {
      final path = await widget.repository.branch(_selected);
      if (mounted && token == _loadToken) {
        setState(() {
          _path = path;
          if (path.isNotEmpty && path.last.id == _selected.id) {
            _selected = path.last;
          }
        });
      }
      _followFrame();
    } catch (_) {
      if (mounted) setState(() => _error = '话题前文读取失败');
    }
  }

  void _changed() {
    if (!mounted) return;
    final current = widget.session.current;
    final replacement =
        current?.parentId == _regeneratingParent && _regeneratingParent != null
        ? current
        : widget.session.queued
              .where(
                (v) =>
                    v.parentId == _regeneratingParent &&
                    _regeneratingParent != null,
              )
              .firstOrNull;
    if (replacement != null) {
      _selected = replacement;
      _regeneratingParent = null;
    }
    setState(() {});
    final revision =
        '${current?.id}:${current?.status}:${widget.session.queued.map((v) => v.id).join(',')}';
    if (revision != _revision) {
      _revision = revision;
      unawaited(_load());
    }
    _followFrame();
  }

  void _followFrame() {
    if (!_follow) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _follow && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _send() async {
    if (_sending) return;
    final draftEpoch = _draftEpoch;
    final question = _input.text;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final row = await widget.session.followUp(_selected, question);
      if (!mounted || draftEpoch != _draftEpoch) return;
      setState(() {
        _selected = row;
        _follow = true;
      });
      // Keep edits typed while the asynchronous submission was being saved.
      if (_input.text == question) {
        _input.clear();
        _inputChanged('');
      }
      await _load();
    } catch (e) {
      if (mounted && draftEpoch == _draftEpoch) {
        setState(
          () => _error = e is StateError ? e.message.toString() : '追问提交失败，请重试',
        );
      }
    } finally {
      if (mounted && draftEpoch == _draftEpoch) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _regenerate(AiExplanation value) async {
    try {
      if (widget.session.busy) throw StateError('请等待当前队列完成或先停止');
      final settings = await widget.repository.settings(value.source.bookId);
      await widget.session.checkScope(value.source, settings);
      _regeneratingParent = value.id;
      await widget.session.explain(value.source, settings, parentId: value.id);
      await _load();
    } catch (e) {
      _regeneratingParent = null;
      if (mounted) {
        setState(
          () => _error = e is StateError ? e.message.toString() : '重新生成失败',
        );
      }
    }
  }

  void _select(AiExplanation value) {
    setState(() {
      _selected = value;
      _follow = true;
      _error = null;
    });
    unawaited(_load());
  }

  Future<void> _versions() async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ExplanationHistoryPage(
          scopeKey: widget.scopeKey,
          canDisplay: widget.canDisplay,
          scopeChanges: widget.scopeChanges,
          repository: widget.repository,
          bookId: widget.initial.source.bookId,
          topic: widget.initial.topic,
          onRegenerate: (value) => unawaited(_regenerate(value)),
          onDiscuss: _select,
          onIdea: widget.onIdea,
          onSource: widget.onSource == null
              ? null
              : (source) {
                  Navigator.pop(context);
                  widget.onSource!(source);
                },
        ),
      ),
    );
  }

  @override
  void didUpdateWidget(CompanionTopicPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      oldWidget.session.removeListener(_changed);
      widget.session.addListener(_changed);
    }
    if (!identical(oldWidget.repository, widget.repository) ||
        oldWidget.initial.topic != widget.initial.topic ||
        oldWidget.initial.source.bookId != widget.initial.source.bookId) {
      _draftTimer?.cancel();
      // Capture and enqueue the old key before adopting the new widget scope.
      unawaited(_saveDraft(_input.text));
      _draftEpoch++;
      _draftRepository = widget.repository;
      _draftTopic = widget.initial.topic;
      _draftRestored = false;
      _edited = false;
      _input.clear();
      _selected = widget.initial;
      _path = [];
      _sending = false;
      _regeneratingParent = null;
      _error = null;
      unawaited(_load());
      unawaited(_restoreDraft());
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    _draftTimer?.cancel();
    unawaited(_saveDraft(_input.text));
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final keyboardCompact =
        MediaQuery.viewInsetsOf(context).bottom > 0 &&
        MediaQuery.sizeOf(context).height < 600;
    final live = widget.session.current;
    final selected = live?.id == _selected.id ? live! : _selected;
    final path = [..._path];
    if (path.isEmpty || path.last.id != selected.id) {
      path.add(selected);
    } else {
      path[path.length - 1] = selected;
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '${widget.initial.wholeBookChat ? '整书聊天' : '伴读话题'} #${widget.initial.topic}',
        ),
        actions: [
          IconButton(
            tooltip: '话题分支与版本',
            onPressed: _versions,
            icon: const Icon(Icons.account_tree_outlined),
          ),
          if (widget.session.busy)
            IconButton(
              tooltip: '停止并暂停队列',
              onPressed: () => widget.session.stop(),
              icon: const Icon(Icons.stop_circle_outlined),
            ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              children: [
                if (!keyboardCompact)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 6,
                    ),
                    child: Text(
                      '原文 [${selected.source.start}, ${selected.source.end}) · 从 #${selected.id} 继续'
                      '${widget.session.queued.isEmpty ? '' : ' · ${widget.session.queued.length} 条排队中'}',
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      _error!,
                      maxLines: keyboardCompact ? 1 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                Expanded(
                  child: NotificationListener<UserScrollNotification>(
                    onNotification: (n) {
                      if (n.direction == ScrollDirection.forward) {
                        setState(() => _follow = false);
                      } else if (n.metrics.extentAfter < 20) {
                        setState(() => _follow = true);
                      }
                      return false;
                    },
                    child: SingleChildScrollView(
                      controller: _scroll,
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (widget.session.quotaNotice.isNotEmpty)
                            Text(widget.session.quotaNotice),
                          ...path.map((item) {
                            final isCurrent = item.id == selected.id;
                            final value = isCurrent
                                ? selected
                                : item.update(
                                    content: item.content.length > 1200
                                        ? '${item.content.substring(0, 1200)}…'
                                        : item.content,
                                  );
                            return DecoratedBox(
                              decoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: isCurrent
                                        ? Theme.of(context).colorScheme.primary
                                        : Theme.of(context).dividerColor,
                                  ),
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  4,
                                  16,
                                  4,
                                  22,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '版本 #${item.id}${item.replyTo == null ? '' : ' · 回复 #${item.replyTo}'}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelMedium
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                    ),
                                    const SizedBox(height: 6),
                                    ExplanationView(
                                      value: value,
                                      scopeKey: widget.scopeKey,
                                      canDisplay: widget.canDisplay,
                                      scopeChanges: widget.scopeChanges,
                                      onSource: widget.onSource,
                                      onIdea: widget.onIdea == null
                                          ? null
                                          : (text) =>
                                                widget.onIdea!(value, text),
                                      onRegenerate:
                                          isCurrent && !widget.session.busy
                                          ? () => _regenerate(value)
                                          : null,
                                    ),
                                    if (!isCurrent)
                                      TextButton(
                                        onPressed: () => _select(item),
                                        child: const Text('从此版本继续追问 / 查看完整内容'),
                                      ),
                                  ],
                                ),
                              ),
                            );
                          }),
                          if (path.length >= 12)
                            const Text('这里只展示最近 12 条前文，可从分支与版本入口查看更早记录。'),
                        ],
                      ),
                    ),
                  ),
                ),
                if (!_follow && widget.session.busy && !keyboardCompact)
                  TextButton(
                    onPressed: () {
                      setState(() => _follow = true);
                      _followFrame();
                    },
                    child: const Text('跟随输出'),
                  ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('follow-up-input'),
                          controller: _input,
                          onChanged: _inputChanged,
                          minLines: 1,
                          maxLines: keyboardCompact ? 1 : 3,
                          maxLength: 2000,
                          decoration: InputDecoration(
                            labelText: '向 #${selected.id} 追问',
                            hintText: '写下追问…',
                            counterText: '',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: _sending ? null : _send,
                        child: Text(
                          _sending
                              ? '保存中…'
                              : widget.session.busy
                              ? '排队追问'
                              : '发送追问',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
