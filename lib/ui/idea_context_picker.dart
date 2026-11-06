import 'dart:async';

import 'package:flutter/material.dart';

import '../ai/models.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';
import '../ideas/attachment.dart';
import '../ideas/attachment_access.dart';
import 'explanation_view.dart';
import 'reading_marks_page.dart';

Future<IdeaAttachment?> pickIdeaContext(
  BuildContext context, {
  required int bookId,
  required IdeaAttachmentAccess access,
}) async {
  final kind = await showModalBottomSheet<String>(
    context: context,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.format_quote),
            title: const Text('从本书阅读标记附带原文'),
            onTap: () => Navigator.pop(sheet, 'original'),
          ),
          ListTile(
            leading: const Icon(Icons.auto_awesome_outlined),
            title: const Text('从本书解释历史选取 AI 片段'),
            onTap: () => Navigator.pop(sheet, 'ai'),
          ),
        ],
      ),
    ),
  );
  if (kind == null || !context.mounted) return null;
  return Navigator.push<IdeaAttachment>(
    context,
    MaterialPageRoute(
      builder: (_) =>
          _IdeaContextPicker(bookId: bookId, access: access, kind: kind),
    ),
  );
}

class _IdeaContextPicker extends StatefulWidget {
  const _IdeaContextPicker({
    required this.bookId,
    required this.access,
    required this.kind,
  });
  final int bookId;
  final IdeaAttachmentAccess access;
  final String kind;
  @override
  State<_IdeaContextPicker> createState() => _IdeaContextPickerState();
}

class _IdeaContextPickerState extends State<_IdeaContextPicker>
    with WidgetsBindingObserver {
  bool _busy = false;
  bool _foreground = true;
  final _scopeChanges = ValueNotifier<int>(0);
  Timer? _timer;
  Object? _scope;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _scope = widget.access.scopeRevision?.call();
    _timer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (!_foreground) return;
      final value = widget.access.scopeRevision?.call();
      if (value != _scope) {
        _scope = value;
        _scopeChanges.value++;
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _scopeChanges.value++;
  }

  Future<bool> _canDisplaySource(SourceSelection source) async {
    if (!_foreground) return false;
    try {
      final settings = await widget.access.ai.settings(widget.bookId);
      if (settings.strict) await widget.access.checkSource(source, settings);
      return mounted;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _canDisplayAi(AiExplanation origin) async {
    if (!_foreground) return false;
    try {
      final settings = await widget.access.ai.settings(widget.bookId);
      await widget.access.checkExplanation(
        origin,
        settings,
        cancelled: () => !mounted,
      );
      return mounted;
    } catch (_) {
      return false;
    }
  }

  Future<void> _choose({
    SourceSelection? source,
    AiExplanation? origin,
    String excerpt = '',
  }) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final policy = await widget.access.ai.store.filterPolicy(widget.bookId);
      IdeaAttachment item;
      if (source != null) {
        if (source.bookId != widget.bookId) throw StateError('原文不属于本书');
        final fresh = await widget.access.ai.store.selection(
          widget.bookId,
          source.start,
          source.end,
        );
        item = IdeaAttachment.original(fresh, filterVersion: policy.version);
      } else {
        final fresh = origin == null
            ? null
            : await widget.access.ai.byId(origin.id);
        if (fresh == null || fresh.source.bookId != widget.bookId) {
          throw StateError('解释出处已不存在');
        }
        item = IdeaAttachment.ai(fresh, excerpt, filterVersion: policy.version);
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, item);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is StateError ? error.message : '上下文读取未完成，请重试'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      if (widget.kind == 'original')
        ReadingMarksPage(
          store: widget.access.ai.store,
          bookId: widget.bookId,
          readOnly: true,
          sourceActionLabel: '附带这段原文',
          scopeChanges: _scopeChanges,
          canDisplay: _canDisplaySource,
          onSource: (value) => _choose(source: value),
        )
      else
        ExplanationHistoryPage(
          repository: widget.access.ai,
          bookId: widget.bookId,
          canDisplay: _canDisplayAi,
          scopeKey: widget.bookId,
          scopeChanges: _scopeChanges,
          onIdea: (origin, text) => _choose(origin: origin, excerpt: text),
        ),
      if (_busy)
        const Positioned.fill(
          child: ColoredBox(
            color: Color(0x66000000),
            child: Center(child: CircularProgressIndicator()),
          ),
        ),
    ],
  );
  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _scopeChanges.dispose();
    super.dispose();
  }
}
