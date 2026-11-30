import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import 'package:flutter/rendering.dart' show ScrollDirection;

import 'copy_text.dart';

import '../ideas/repository.dart';
import '../ideas/history_access.dart';
import '../ideas/summary_context.dart';
import '../ideas/discussion_draft.dart';
import '../ideas/reply_identity.dart';
import '../ideas/reply_draft_store.dart';
import '../ideas/attachment_access.dart';
import '../ideas/attachment.dart';
import '../ideas/revision_context.dart';
import '../ai/repository.dart';
import 'idea_context_editor.dart';
import 'idea_context_picker.dart';
import '../data/reader_store.dart';
import '../core/text_blocks.dart';
import '../core/draft_write_queue.dart';
import '../ideas/session.dart';
import '../data/library_files.dart';
import 'ai_markdown.dart';
import 'explanation_view.dart' show explanationStatus;
import 'idea_editor.dart';
import 'summary_editor.dart';
import 'idea_preview.dart';

class IdeaLibraryPage extends StatefulWidget {
  const IdeaLibraryPage({
    super.key,
    required this.repository,
    required this.session,
    required this.onOpen,
    this.bookId,
    this.bookTitle,
    this.onNew,
    this.onSource,
  });
  final IdeaRepository repository;
  final IdeaSession session;
  final int? bookId;
  final String? bookTitle;
  final Future<void> Function(Idea) onOpen;
  final Future<void> Function()? onNew;
  final Future<void> Function(SourceSelection)? onSource;
  @override
  State<IdeaLibraryPage> createState() => _IdeaLibraryPageState();
}

class _IdeaLibraryPageState extends State<IdeaLibraryPage> {
  final _query = TextEditingController(), _tag = TextEditingController();
  List<Idea> _items = [];
  final _selected = <int>{};
  final List<int?> _cursors = [null];
  int _page = 0, _generation = 0;
  bool _busy = false, _more = false;
  bool _exporting = false;
  bool _favorites = false, _deleted = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    _load();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _load({int page = 0, bool reset = false}) async {
    final token = ++_generation;
    if (reset) {
      _cursors.clear();
      _cursors.add(null);
      _selected.clear();
    }
    setState(() => _busy = true);
    try {
      final items = await widget.repository.list(
        bookId: widget.bookId,
        before: _cursors[page],
        query: _query.text,
        tag: _tag.text.trim(),
        favoritesOnly: _favorites,
        deleted: _deleted,
      );
      if (mounted && token == _generation) {
        setState(() {
          _items = items;
          _page = page;
          _more = items.length == 20;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted && token == _generation) {
        setState(() => _error = '读取失败，请检查查找词和存储空间');
      }
    } finally {
      if (mounted && token == _generation) setState(() => _busy = false);
    }
  }

  Future<void> _manage(Idea idea, String action) async {
    try {
      if (action == 'edit') {
        if (widget.session.busy) throw StateError('请等待 AI 任务完成后编辑');
        await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) => IdeaEditorPage(
              repository: widget.repository,
              idea: idea,
              onSource: widget.onSource,
              contextAccess: IdeaAttachmentAccess(
                widget.session.ai,
                checkSource: (source, settings) => checkIdeaSourceAcrossBooks(
                  widget.repository.store,
                  source,
                  settings,
                  liveCheck: widget.session.checkSource,
                ),
                scopeRevision: widget.session.scopeRevision,
              ),
            ),
          ),
        );
      } else if (action == 'favorite') {
        await widget.repository.favorite(idea.id, !idea.favorite);
      } else if (action == 'restore') {
        await widget.repository.archive(idea.id, false);
      } else if (action == 'delete') {
        if (widget.session.busy) throw StateError('请等待 AI 任务完成后删除');
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('删除这条点子？'),
            content: const Text('从常用列表隐藏，旧点子、修改版本和 AI 讨论保留。可在“已删除”中恢复。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('删除'),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
        await widget.repository.archive(idea.id, true);
        _selected.remove(idea.id);
      }
      if (mounted) await _load(reset: true);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _summary() async {
    try {
      var owner = widget.bookId;
      final crossBook = owner == null;
      if (crossBook) {
        final sources = <int, String>{};
        for (final id in _selected) {
          final note = await widget.repository.byId(id);
          if (note == null || note.deleted) throw StateError('所选点子已变化，请重新选择');
          sources[note.bookId] = note.bookTitle;
        }
        if (!mounted) return;
        owner = await showDialog<int>(
          context: context,
          builder: (context) => SimpleDialog(
            title: const Text('选择模型配置与用量归属'),
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 24, vertical: 8),
                child: Text(
                  '使用所选书的总结模型、语气和提示词，用量记到该书。每本来源书仍按自己的防剧透与过滤设置核验；只发送所选点子及其附带片段。',
                ),
              ),
              for (final entry in sources.entries)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, entry.key),
                  child: Text(entry.value),
                ),
            ],
          ),
        );
        if (owner == null || !mounted) return;
      }
      if (!mounted) return;
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => IdeaHistoryPage(
            repository: widget.repository,
            session: widget.session,
            bookId: owner!,
            startSummary: _selected.toList(),
            crossBookSummary: crossBook,
            onSource: widget.onSource,
          ),
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _export(bool json) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    Directory? work;
    try {
      work = await Directory.systemTemp.createTemp('bandu-ideas-');
      final file = await exportIdeas(
        widget.repository.store,
        work,
        bookId: widget.bookId,
        json: json,
      );
      final saved = await saveGeneratedFile(file);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              saved
                  ? '已导出全部${widget.bookId == null ? '书籍' : '本书'}点子及讨论版本（包含未在当前页显示的记录）'
                  : '已取消导出',
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted) setState(() => _error = '导出未完成，请检查存储空间和文件权限');
    } finally {
      try {
        if (work != null) await work.delete(recursive: true);
      } catch (_) {}
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    _query.dispose();
    _tag.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: Text(widget.bookId == null ? '总灵感库' : '本书灵感'),
      actions: [
        PopupMenuButton<bool>(
          tooltip: '导出灵感',
          icon: const Icon(Icons.file_download_outlined),
          enabled: !_exporting,
          onSelected: _export,
          itemBuilder: (_) => [
            const PopupMenuItem(value: false, child: Text('导出 Markdown')),
            const PopupMenuItem(value: true, child: Text('导出 JSON')),
          ],
        ),
        if (widget.bookId != null)
          IconButton(
            tooltip: '本书总结历史',
            icon: const Icon(Icons.summarize_outlined),
            onPressed: () => Navigator.push<void>(
              context,
              MaterialPageRoute(
                builder: (_) => IdeaHistoryPage(
                  repository: widget.repository,
                  session: widget.session,
                  bookId: widget.bookId!,
                ),
              ),
            ),
          ),
      ],
    ),
    floatingActionButton: widget.onNew == null
        ? null
        : FloatingActionButton.extended(
            onPressed: () async {
              await widget.onNew!();
              if (mounted) await _load(reset: true);
            },
            icon: const Icon(Icons.edit_outlined),
            label: const Text('新点子'),
          ),
    body: CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.bookTitle != null)
                  PaperSectionTitle(widget.bookTitle!),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final filter in const [
                      ('all', '全部点子'),
                      ('favorites', '收藏'),
                      ('deleted', '已删除'),
                    ])
                      ChoiceChip(
                        label: Text(filter.$2),
                        showCheckmark: false,
                        selected:
                            filter.$1 ==
                            (_deleted
                                ? 'deleted'
                                : _favorites
                                ? 'favorites'
                                : 'all'),
                        onSelected: (_) {
                          setState(() {
                            _favorites = filter.$1 == 'favorites';
                            _deleted = filter.$1 == 'deleted';
                          });
                          _load(reset: true);
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _query,
                        maxLength: 200,
                        key: const ValueKey('idea-search'),
                        onSubmitted: (_) => _load(reset: true),
                        decoration: const InputDecoration(
                          labelText: '查找点子或书名',
                          counterText: '',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 100,
                      child: TextField(
                        controller: _tag,
                        maxLength: 30,
                        key: const ValueKey('idea-tag-filter'),
                        onSubmitted: (_) => _load(reset: true),
                        decoration: const InputDecoration(
                          labelText: '标签',
                          counterText: '',
                          isDense: true,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '查找点子',
                      onPressed: () => _load(reset: true),
                      icon: const Icon(Icons.search),
                    ),
                  ],
                ),
                if (!_deleted && _selected.isNotEmpty)
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('已选 ${_selected.length} / 20'),
                      TextButton.icon(
                        onPressed: _selected.isEmpty || widget.session.busy
                            ? null
                            : _summary,
                        icon: const Icon(Icons.subject_outlined, size: 18),
                        label: const Text('总结所选点子'),
                      ),
                    ],
                  ),
                if (widget.bookId == null && _selected.isNotEmpty)
                  const Text('跨书总结时，可选择使用哪本书的模型和额度。'),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (_busy || _exporting)
          const SliverToBoxAdapter(child: LinearProgressIndicator()),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 90),
          sliver: SliverList.builder(
            itemCount: _items.length + 1,
            itemBuilder: (context, i) {
              if (i == _items.length) {
                return Column(
                  children: [
                    if (_items.isEmpty && !_busy)
                      const Padding(
                        padding: EdgeInsets.all(24),
                        child: Text('还没有符合条件的点子。'),
                      ),
                    Wrap(
                      children: [
                        if (_page > 0)
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => _load(page: _page - 1),
                            child: const Text('较新的点子'),
                          ),
                        if (_more)
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () {
                                    if (_cursors.length <= _page + 1) {
                                      _cursors.add(_items.last.id);
                                    } else {
                                      _cursors[_page + 1] = _items.last.id;
                                    }
                                    _load(page: _page + 1);
                                  },
                            child: const Text('较早的点子'),
                          ),
                      ],
                    ),
                  ],
                );
              }
              final item = _items[i];
              final theme = Theme.of(context);
              return DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: theme.colorScheme.outlineVariant),
                  ),
                ),
                child: ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 10,
                  ),
                  selected: _selected.contains(item.id),
                  selectedTileColor: theme.colorScheme.secondaryContainer,
                  leading: _deleted
                      ? const Icon(Icons.lightbulb_outline)
                      : Checkbox(
                          value: _selected.contains(item.id),
                          onChanged: (value) => setState(() {
                            if (value == true && _selected.length < 20) {
                              _selected.add(item.id);
                            } else if (value != true) {
                              _selected.remove(item.id);
                            }
                          }),
                        ),
                  title: Text(
                    item.title.isEmpty ? ideaPreview(item.body) : item.title,
                    style: theme.textTheme.titleLarge?.copyWith(fontSize: 19),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (item.title.isNotEmpty &&
                            item.body.trim().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              ideaPreview(item.body),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        Text(
                          [
                            '${item.favorite ? '★ ' : ''}${item.bookTitle}',
                            ...item.tags.map((tag) => '#$tag'),
                          ].join('  ·  '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  trailing: PopupMenuButton<String>(
                    tooltip: '管理点子',
                    onSelected: (action) => _manage(item, action),
                    itemBuilder: (_) => [
                      if (!_deleted)
                        const PopupMenuItem(value: 'edit', child: Text('编辑点子')),
                      PopupMenuItem(
                        value: 'favorite',
                        child: Text(item.favorite ? '取消收藏' : '收藏'),
                      ),
                      if (_deleted)
                        const PopupMenuItem(
                          value: 'restore',
                          child: Text('恢复点子'),
                        )
                      else
                        const PopupMenuItem(
                          value: 'delete',
                          child: Text('删除点子'),
                        ),
                    ],
                  ),
                  onTap: () async {
                    await widget.onOpen(item);
                    if (mounted) await _load(page: _page);
                  },
                ),
              );
            },
          ),
        ),
      ],
    ),
  );
}

class IdeaComposePage extends StatefulWidget {
  const IdeaComposePage({
    super.key,
    required this.repository,
    required this.bookId,
    required this.bookTitle,
    this.explanationId,
    this.excerpt = '',
    this.onLibrary,
    this.contextAccess,
    this.initialAttachments = const [],
    this.onSource,
  });
  final IdeaRepository repository;
  final int bookId;
  final String bookTitle, excerpt;
  final int? explanationId;
  final Future<void> Function()? onLibrary;
  final IdeaAttachmentAccess? contextAccess;
  final List<IdeaAttachment> initialAttachments;
  final Future<void> Function(SourceSelection)? onSource;
  @override
  State<IdeaComposePage> createState() => _IdeaComposePageState();
}

/// Returning an idea and a discussion choice separates local saving from paid
/// generation. A failed API call can never lose the newly saved original.
class IdeaComposeResult {
  const IdeaComposeResult(this.idea, this.discuss);
  final Idea idea;
  final bool discuss;
}

class _IdeaComposePageState extends State<IdeaComposePage>
    with WidgetsBindingObserver {
  final _body = TextEditingController(),
      _tags = TextEditingController(),
      _title = TextEditingController();
  Timer? _timer;
  bool _saving = false, _edited = false, _saved = false;
  bool _committing = false;
  bool _restoringDraft = true, _draftRestoreFailed = false;
  bool _restoreRunning = false;
  bool get _blocked => _saving || _restoringDraft || _draftRestoreFailed;
  String? _error;
  String? _notice;
  bool _pendingLegacy = false;
  late List<IdeaAttachment> _attachments = List.of(widget.initialAttachments);
  List<IdeaAttachment> _pendingAttachments = [];
  late IdeaLegacyContext _legacy = (
    explanationId: widget.explanationId,
    excerpt: widget.excerpt,
  );
  late final _access =
      widget.contextAccess ??
      IdeaAttachmentAccess(
        AiRepository(widget.repository.store),
        checkSource: (source, settings) =>
            checkDetachedIdeaSource(widget.repository.store, source, settings),
      );
  String get _name => 'new:${widget.bookId}:${widget.explanationId ?? 0}';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restore();
  }

  Future<void> _restore() async {
    if (_restoreRunning) return;
    _restoreRunning = true;
    setState(() {
      _restoringDraft = true;
      _draftRestoreFailed = false;
      _error = null;
    });
    try {
      final repository = widget.repository, name = _name;
      final text = await DraftIoQueue.run(
        repository.store,
        'idea-draft:$name',
        () => repository.draft(name),
      );
      if (mounted && !_edited && text.isNotEmpty) {
        Map<String, dynamic> j;
        try {
          j = jsonDecode(text) as Map<String, dynamic>;
        } on FormatException {
          final prefix = text.trimLeft();
          if (prefix.startsWith('{') ||
              prefix.startsWith('[') ||
              prefix.startsWith('"')) {
            rethrow;
          }
          j = {'body': text, 'tags': '', 'title': ''};
        }
        final savedContext = IdeaRevisionContext.decode(
          j['context'],
          bookId: widget.bookId,
        );
        var attachments = List<IdeaAttachment>.of(
          savedContext?.attachments ?? _attachments,
        );
        var pending = <IdeaAttachment>[];
        final legacy = savedContext?.legacy ?? _legacy;
        if (savedContext != null) {
          for (final incoming in widget.initialAttachments) {
            if (attachments.any((a) => _sameContext(a, incoming))) continue;
            try {
              attachments = IdeaAttachment.decode(
                [...attachments.map((a) => a.toJson()), incoming.toJson()],
                ownerBookId: widget.bookId,
                hasLegacy: legacy.explanationId != null,
                legacyUnits: legacy.excerpt.length,
              );
            } catch (_) {
              pending.add(incoming);
            }
          }
        }
        _body.text = j['body'] as String;
        _tags.text = j['tags'] as String;
        _title.text = j['title'] as String? ?? '';
        setState(() {
          _legacy = legacy;
          _attachments = attachments;
          _pendingAttachments = pending;
          _pendingLegacy =
              savedContext != null &&
              widget.explanationId != null &&
              (legacy.explanationId != widget.explanationId ||
                  legacy.excerpt != widget.excerpt);
          _notice = _pendingLegacy || pending.isNotEmpty
              ? '已保留草稿原有上下文；本次选择尚未附带，可移除部分上下文后再加入。'
              : '已恢复草稿及附带上下文。';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _draftRestoreFailed = true;
          _error = '草稿读取失败，原记录已保留。请重试后继续编辑。';
        });
      }
    } finally {
      _restoreRunning = false;
      if (mounted) setState(() => _restoringDraft = false);
    }
  }

  String get _draftText => _saved
      ? ''
      : jsonEncode({
          'body': _body.text,
          'tags': _tags.text,
          'title': _title.text,
          'context': {
            'explanation': _legacy.explanationId,
            'excerpt': _legacy.excerpt,
            'attachments': _attachments.map((a) => a.toJson()).toList(),
          },
        });
  Future<void> _draft() async {
    if (_restoringDraft || _draftRestoreFailed || _committing) return;
    try {
      await _writeDraft(_draftText);
    } catch (_) {
      if (mounted) setState(() => _error = '草稿保存失败，请先复制文字');
    }
  }

  Future<void> _writeDraft(String text) {
    final repository = widget.repository, name = _name;
    return DraftIoQueue.run(
      repository.store,
      'idea-draft:$name',
      () => repository.saveDraft(name, text),
    );
  }

  void _changed(String _) {
    _edited = true;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 500), _draft);
  }

  bool _sameContext(IdeaAttachment a, IdeaAttachment b) =>
      a.kind == b.kind &&
      a.bookId == b.bookId &&
      a.start == b.start &&
      a.end == b.end &&
      a.explanationId == b.explanationId &&
      a.text == b.text &&
      a.sourceHash == b.sourceHash &&
      a.filterVersion == b.filterVersion;

  void _appendContext(IdeaAttachment item) {
    if (_attachments.any((a) => _sameContext(a, item))) {
      setState(() => _notice = '这段上下文已经附带。');
      return;
    }
    final next = IdeaAttachment.decode(
      [..._attachments.map((a) => a.toJson()), item.toJson()],
      ownerBookId: widget.bookId,
      hasLegacy: _legacy.explanationId != null,
      legacyUnits: _legacy.excerpt.length,
    );
    setState(() {
      _attachments = next;
      _error = null;
    });
    _changed('');
  }

  Future<void> _addContext({
    IdeaAttachment? pending,
    bool incomingLegacy = false,
  }) async {
    if (_blocked) return;
    setState(() => _saving = true);
    try {
      var item = pending;
      if (incomingLegacy) {
        final origin = widget.explanationId == null
            ? null
            : await _access.ai.byId(widget.explanationId!);
        if (origin == null) throw StateError('本次解释出处已不存在');
        item = IdeaAttachment.ai(
          origin,
          widget.excerpt,
          filterVersion: (await widget.repository.store.filterPolicy(
            widget.bookId,
          )).version,
        );
      }
      if (!mounted) return;
      item ??= await pickIdeaContext(
        context,
        bookId: widget.bookId,
        access: _access,
      );
      if (!mounted || item == null) return;
      _appendContext(item);
      setState(() {
        if (pending != null) {
          _pendingAttachments = _pendingAttachments
              .where((a) => a.key != pending.key)
              .toList();
        }
        if (incomingLegacy) _pendingLegacy = false;
      });
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is StateError ? error.message : '上下文未加入，请重试',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save(bool discuss) async {
    if (_blocked) return;
    setState(() => _saving = true);
    _timer?.cancel();
    _committing = true;
    try {
      final repository = widget.repository, name = _name;
      final draft = _draftText,
          body = _body.text,
          tags = _tags.text,
          title = _title.text;
      final bookId = widget.bookId, legacy = _legacy;
      final attachments = List<IdeaAttachment>.of(_attachments);
      final idea = await DraftIoQueue.run(
        repository.store,
        'idea-draft:$name',
        () async {
          // Preserve this exact input if validation fails, and make normal
          // shutdown drain the whole explicit save/clear rather than one SQL call.
          await repository.saveDraft(name, draft);
          final idea = await repository.add(
            bookId,
            body,
            IdeaRepository.tagsFrom(tags),
            explanationId: legacy.explanationId,
            excerpt: legacy.excerpt,
            title: title,
            attachments: attachments,
          );
          await repository.saveDraft(name, '');
          return idea;
        },
      );
      _saved = true;
      if (mounted) Navigator.pop(context, IdeaComposeResult(idea, discuss));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      _committing = false;
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _timer?.cancel();
      unawaited(_draft());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    // Capture synchronously before controllers are disposed.
    if (!_restoringDraft && !_draftRestoreFailed && !_committing) {
      final text = _draftText;
      unawaited(_writeDraft(text).catchError((Object _) {}));
    }
    _body.dispose();
    _tags.dispose();
    _title.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('写点子'),
      actions: [
        if (widget.onLibrary != null)
          IconButton(
            tooltip: '本书点子库',
            icon: const Icon(Icons.lightbulb_outline),
            onPressed: widget.onLibrary,
          ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(widget.bookTitle, style: Theme.of(context).textTheme.titleMedium),
        if (_restoringDraft) const Text('正在读取草稿…'),
        if (_draftRestoreFailed)
          TextButton(onPressed: _restore, child: const Text('重试读取草稿')),
        const SizedBox(height: 16),
        TextField(
          key: const ValueKey('idea-title'),
          enabled: !_blocked,
          controller: _title,
          maxLength: 120,
          onChanged: _changed,
          decoration: const InputDecoration(labelText: '点子标题（可选）'),
        ),
        TextField(
          key: const ValueKey('idea-body'),
          enabled: !_blocked,
          controller: _body,
          autofocus: true,
          minLines: 4,
          maxLines: 10,
          maxLength: 8000,
          onChanged: _changed,
          decoration: const InputDecoration(
            labelText: '记下你的想法、猜测或问题',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('idea-tags'),
          enabled: !_blocked,
          controller: _tags,
          onChanged: _changed,
          maxLength: 380,
          decoration: const InputDecoration(
            labelText: '标签，用逗号分隔',
            hintText: '人物，种族，伏笔',
          ),
        ),
        const SizedBox(height: 16),
        IdeaContextEditor(
          onSource: widget.onSource,
          bookId: widget.bookId,
          access: _access,
          attachments: _attachments,
          legacy: _legacy,
          enabled: !_blocked,
          onAdd: _addContext,
          onRemove: (key) {
            setState(
              () => _attachments = _attachments
                  .where((a) => a.key != key)
                  .toList(),
            );
            _changed('');
          },
          onRemoveLegacy: () {
            setState(() => _legacy = (explanationId: null, excerpt: ''));
            _changed('');
          },
        ),
        if (_pendingLegacy)
          TextButton(
            onPressed: _blocked
                ? null
                : () => _addContext(incomingLegacy: true),
            child: const Text('附带本次选择的解释片段'),
          ),
        for (final pending in _pendingAttachments)
          TextButton(
            onPressed: _blocked ? null : () => _addContext(pending: pending),
            child: const Text('附带本次选择的原文'),
          ),
        if (_notice != null) Text(_notice!),
        if (_error != null)
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton(
              onPressed: _blocked ? null : () => _save(true),
              child: const Text('保存并与 AI 讨论'),
            ),
            OutlinedButton(
              onPressed: _blocked ? null : () => _save(false),
              child: const Text('仅保存'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const Text('原始点子始终保留。讨论会使用本书的接口、语气与防剧透设置；仅保存不请求 AI。'),
      ],
    ),
  );
}

class IdeaHistoryPage extends StatefulWidget {
  const IdeaHistoryPage({
    super.key,
    required this.repository,
    required this.session,
    required this.bookId,
    this.idea,
    this.discussOnOpen = false,
    this.startSummary,
    this.crossBookSummary = false,
    this.onSource,
  });
  final IdeaRepository repository;
  final IdeaSession session;
  final int bookId;
  final Idea? idea;
  final bool discussOnOpen;
  final List<int>? startSummary;
  final bool crossBookSummary;
  final Future<void> Function(SourceSelection)? onSource;
  @override
  State<IdeaHistoryPage> createState() => _IdeaHistoryPageState();
}

class _IdeaHistoryPageState extends State<IdeaHistoryPage>
    with WidgetsBindingObserver {
  final _input = TextEditingController(), _scroll = ScrollController();
  List<IdeaRun> _runs = [];
  IdeaRun? _parent;
  int? _summaryEditId;
  int? _unavailableParentId, _unavailableEditId;
  final _cursors = <int?>[null];
  int _page = 0, _loadToken = 0;
  String _revision = '', _error = '';
  late List<String> _labels = widget.idea?.tags ?? const [];
  Idea? _latestNote;
  bool _follow = true, _inputEdited = false;
  bool _selectionEdited = false, _suppressDefaultParent = false;
  bool _discussionDraftStructured = false;
  ReplyDraftIdentity _replyIdentity = const ReplyDraftIdentity();
  bool _restoringDraft = true, _draftRestoreFailed = false;
  late final _historyAccess = IdeaHistoryAccess(
    widget.repository,
    widget.session.ai,
    checkSource: widget.session.checkSource,
    scopeRevision: widget.session.scopeRevision,
  );
  final _historyWarnings = <int, String?>{};
  final _summaryEditWarnings = <(int, int), String?>{};
  final _revealedHistory = <int>{};
  Map<int, Map<String, dynamic>> _displaySnapshots = {};
  final _contextAccessCache = <(int, bool), IdeaAttachmentAccess>{};
  IdeaAttachmentAccess _contextAccess(int book, {bool detached = false}) {
    final key = (book, detached);
    final cached = _contextAccessCache[key];
    if (cached != null) return cached;
    if (_contextAccessCache.length >= 64) {
      _contextAccessCache.remove(_contextAccessCache.keys.first);
    }
    return _contextAccessCache[key] = IdeaAttachmentAccess(
      widget.session.ai,
      checkSource: detached
          ? (source, settings) => checkIdeaSourceAcrossBooks(
              widget.repository.store,
              source,
              settings,
              liveCheck: widget.session.checkSource,
            )
          : widget.session.checkSource,
      scopeRevision: widget.session.scopeRevision,
    );
  }

  Object? _historyScope = Object();
  int _historyToken = 0;
  bool _checkingHistory = false, _historyCheckScheduled = false;
  bool _noteChecked = false;
  String? _noteWarning;
  Timer? _timer;
  late final Future<void> _initialHistoryLoad;
  String get _draftName => widget.idea == null
      ? 'summary:${widget.bookId}'
      : 'reply:${widget.idea!.id}';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session.addListener(_changed);
    _initialHistoryLoad = _load();
    unawaited(_restore());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.discussOnOpen) {
        unawaited(_work(() => widget.session.discuss(widget.idea!)));
      }
      if (widget.startSummary != null) {
        unawaited(
          _work(
            () => widget.crossBookSummary
                ? widget.session.summarizeAcrossBooks(
                    widget.bookId,
                    widget.startSummary!,
                  )
                : widget.session.summarize(widget.bookId, widget.startSummary!),
          ),
        );
      }
    });
  }

  Future<void> _restore() async {
    try {
      final repository = widget.repository, name = _draftName;
      final text = await DraftIoQueue.run(
        repository.store,
        'idea-draft:$name',
        () => bindStoredReplyDraft(repository, name),
      );
      if (!mounted) return;
      if (widget.idea != null) {
        await _initialHistoryLoad;
        if (!mounted) return;
        final draft = DiscussionReplyDraft.decode(text);
        final parent = draft.parentId == null
            ? null
            : await repository.run(draft.parentId!);
        if (!mounted) return;
        if (!_inputEdited) _input.text = draft.text;
        if (!_selectionEdited && draft.hasSelection) {
          final valid =
              !draft.unavailable &&
              (draft.parentId == null ||
                  (parent != null &&
                      parent.bookId == widget.bookId &&
                      parent.ideaId == widget.idea!.id &&
                      parent.kind == 'discussion' &&
                      parent.created == draft.identity.parentCreated));
          setState(() {
            _replyIdentity = valid
                ? draft.identity
                : ReplyDraftIdentity(
                    parentCreated: draft.identity.parentCreated,
                    unavailable: true,
                  );
            _discussionDraftStructured = true;
            _suppressDefaultParent = true;
            _parent = valid ? parent : null;
            _unavailableParentId = valid ? null : draft.parentId;
            if (!valid) _error = '草稿保留；原讨论分支已不存在或不属于此点子，请重新选择回答';
          });
          unawaited(_checkHistory());
        }
        return;
      }
      final draft = SummaryReplyDraft.decode(text);
      final parent = draft.parentId == null
          ? null
          : await widget.repository.run(draft.parentId!);
      final edit = draft.editId == null
          ? null
          : await widget.repository.store.summaryEdit(draft.editId!);
      if (!mounted) return;
      if (!_inputEdited) _input.text = draft.text;
      if (!_selectionEdited && draft.parentId != null) {
        final valid =
            !draft.identity.unavailable &&
            parent != null &&
            parent.bookId == widget.bookId &&
            parent.ideaId == null &&
            parent.kind == 'summary' &&
            parent.created == draft.identity.parentCreated &&
            (draft.editId == null ||
                (edit != null &&
                    edit.runId == parent.id &&
                    edit.created == draft.identity.editCreated));
        setState(() {
          _replyIdentity = valid
              ? draft.identity
              : ReplyDraftIdentity(
                  parentCreated: draft.identity.parentCreated,
                  editCreated: draft.identity.editCreated,
                  unavailable: true,
                );
          _suppressDefaultParent = true;
          _parent = valid ? parent : null;
          _summaryEditId = valid ? draft.editId : null;
          _unavailableParentId = valid ? null : draft.parentId;
          _unavailableEditId = valid ? null : draft.editId;
          if (!valid) _error = '草稿保留；原分支或整理稿已不存在，请重新选择总结';
        });
        unawaited(_checkHistory());
      }
    } catch (_) {
      _draftRestoreFailed = true;
      if (mounted) setState(() => _error = '草稿读取失败');
    } finally {
      if (mounted) {
        setState(() => _restoringDraft = false);
        if (!_draftRestoreFailed &&
            ((widget.idea != null && _inputEdited) ||
                _replyIdentity.unavailable)) {
          unawaited(_saveDraft(_input.text));
        }
      } else {
        _restoringDraft = false;
      }
    }
  }

  Future<void> _saveDraft(String value) async {
    if ((_restoringDraft || _draftRestoreFailed) &&
        !_inputEdited &&
        !_selectionEdited) {
      return;
    }
    final selection = widget.idea == null
        ? SummaryReplyDraft(
            value,
            parentId: _parent?.id ?? _unavailableParentId,
            editId: _summaryEditId ?? _unavailableEditId,
            identity: ReplyDraftIdentity(
              parentCreated: (_parent?.id ?? _unavailableParentId) == null
                  ? null
                  : _parent?.created ?? _replyIdentity.parentCreated,
              editCreated: (_summaryEditId ?? _unavailableEditId) == null
                  ? null
                  : _replyIdentity.editCreated,
              unavailable: _replyIdentity.unavailable,
            ),
          )
        : null;
    final preserveStoredSelection =
        selection != null &&
        !_selectionEdited &&
        (_restoringDraft || _draftRestoreFailed);
    final preserveUnrestoredText =
        !_inputEdited &&
        _selectionEdited &&
        (_restoringDraft || _draftRestoreFailed);
    final discussion = widget.idea == null
        ? null
        : DiscussionReplyDraft(
            value,
            parentId: _parent?.id ?? _unavailableParentId,
            hasSelection:
                _discussionDraftStructured || _inputEdited || _selectionEdited,
            identity: ReplyDraftIdentity(
              parentCreated: (_parent?.id ?? _unavailableParentId) == null
                  ? null
                  : _parent?.created ?? _replyIdentity.parentCreated,
              unavailable: _replyIdentity.unavailable,
            ),
          );
    final preserveDiscussionSelection =
        discussion != null &&
        !_selectionEdited &&
        (_restoringDraft || _draftRestoreFailed);
    final repository = widget.repository, name = _draftName;
    final write = DraftIoQueue.run(
      repository.store,
      'idea-draft:$name',
      () async {
        if (discussion != null) {
          var target = discussion;
          if (preserveUnrestoredText) {
            final stored = DiscussionReplyDraft.decode(
              await bindStoredReplyDraft(repository, name),
            );
            target = discussion.withText(stored.text);
          } else if (preserveDiscussionSelection) {
            final stored = DiscussionReplyDraft.decode(
              await bindStoredReplyDraft(repository, name),
            );
            if (stored.hasSelection) {
              target = stored.withText(value);
            } else if (discussion.parentId == null) {
              // No saved identity and no displayed parent yet: retain legacy
              // semantics until the initial history lookup establishes it.
              target = DiscussionReplyDraft(value, hasSelection: false);
            }
          }
          await repository.saveDraft(name, target.encode());
          return;
        }
        var target = selection;
        var text = value;
        if (preserveUnrestoredText) {
          text = SummaryReplyDraft.decode(
            await bindStoredReplyDraft(repository, name),
          ).text;
        } else if (preserveStoredSelection) {
          // Typing is allowed while restoration waits for older route writes.
          // Resolve the saved branch in this same queue before replacing its
          // text; a default history row is not an explicit branch selection.
          final stored = SummaryReplyDraft.decode(
            await bindStoredReplyDraft(repository, name),
          );
          if (stored.parentId != null) target = stored;
        }
        final body = target == null ? text : target.withText(text).encode();
        await repository.saveDraft(name, body);
      },
    );
    try {
      await write;
    } catch (_) {
      if (mounted) setState(() => _error = '草稿保存失败，请先复制');
    }
  }

  Future<void> _load({int? page}) async {
    final token = ++_loadToken, target = page ?? _page;
    try {
      final rows = await widget.repository.runs(
        widget.bookId,
        ideaId: widget.idea?.id,
        before: _cursors[target],
      );
      if (mounted && token == _loadToken) {
        setState(() {
          _runs = rows;
          _displaySnapshots = {
            for (final row in rows) row.id: historyDisplaySnapshot(row),
          };
          _page = target;
          if (_parent == null && !_suppressDefaultParent && target == 0) {
            _parent = rows.firstOrNull;
          }
        });
        unawaited(_checkHistory());
      }
    } catch (_) {
      if (mounted) setState(() => _error = '记录读取失败');
    }
  }

  void _changed() {
    if (!mounted) return;
    final s = widget.session, r = s.current;
    setState(() {});
    if (r?.bookId != widget.bookId || r?.ideaId != widget.idea?.id) return;
    final revision = '${r?.id}:${s.busy}';
    if (_revision != revision) {
      _revision = revision;
      if (_page == 0) unawaited(_load());
      if (!s.busy &&
          r != null &&
          !_replyIdentity.unavailable &&
          (r.kind == 'discussion' || r.kind == 'summary')) {
        _parent = r;
        _summaryEditId = null;
        _replyIdentity = ReplyDraftIdentity(parentCreated: r.created);
        _unavailableParentId = null;
        _unavailableEditId = null;
      }
    }
    if (_follow && s.busy) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _follow && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
  }

  Future<void> _work(Future<void> Function() task) async {
    setState(() => _error = '');
    try {
      await task();
      if (mounted) await _load(page: 0);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    if (!_maySend) {
      setState(() => _error = '所选来源尚未通过当前范围检查；查看旧历史不会放宽新请求范围');
      return;
    }
    // Keep the draft until a response record actually exists, including failed
    // preflight. On successful dispatch that record contains the question.
    final previous = widget.session.current?.id;
    if (widget.idea == null && _parent == null) return;
    await _work(
      () => widget.idea == null
          ? widget.session.followSummary(
              _parent!,
              text,
              editId: _summaryEditId,
              editCreated: _replyIdentity.editCreated,
            )
          : widget.session.discuss(
              widget.idea!,
              question: text,
              parent: _parent,
            ),
    );
    final created = widget.session.current;
    if (mounted &&
        created != null &&
        created.id != previous &&
        created.bookId == widget.bookId &&
        created.ideaId == widget.idea?.id) {
      if (_input.text.trim() == text) {
        _input.clear();
        await _saveDraft('');
      }
    }
  }

  Future<void> _chooseSummaryEdit(IdeaRun run) async {
    final scope = widget.session.scopeRevision();
    try {
      final edit = await widget.repository.store.latestSummaryEdit(run.id);
      if (!mounted) return;
      if (edit == null) {
        setState(() => _error = '本条总结还没有已保存的整理稿；请先整理保存，或从 AI 回答继续');
        return;
      }
      final warning = await _historyAccess.summaryEditWarning(
        run,
        edit.id,
        cancelled: () => !mounted || scope != widget.session.scopeRevision(),
      );
      if (!mounted || scope != widget.session.scopeRevision()) {
        return;
      }
      if (warning != null) {
        setState(() => _error = warning);
        return;
      }
      setState(() {
        _summaryEditWarnings[(run.id, edit.id)] = null;
        _parent = run;
        _replyIdentity = ReplyDraftIdentity(
          parentCreated: run.created,
          editCreated: edit.created,
        );
        _summaryEditId = edit.id;
        _unavailableParentId = null;
        _unavailableEditId = null;
        _selectionEdited = true;
        _suppressDefaultParent = false;
        _error = '';
      });
      unawaited(_saveDraft(_input.text));
    } catch (_) {
      if (mounted) setState(() => _error = '读取整理稿失败');
    }
  }

  bool get _historyCurrent => _historyScope == widget.session.scopeRevision();
  bool _historyPermitted(int id) =>
      _historyCurrent &&
      _historyWarnings.containsKey(id) &&
      _historyWarnings[id] == null;
  bool _historyVisible(int id) =>
      _historyCurrent &&
      (_historyPermitted(id) || _revealedHistory.contains(id));
  bool get _excerptVisible =>
      _historyCurrent &&
      ((_noteChecked && _noteWarning == null) ||
          _revealedHistory.contains(-(widget.idea?.id ?? 0)));
  bool get _maySend {
    if (_restoringDraft ||
        _replyIdentity.unavailable ||
        (_draftRestoreFailed && !_selectionEdited) ||
        (_unavailableParentId != null && !_selectionEdited)) {
      return false;
    }
    if (!_historyCurrent) return false;
    if (widget.idea != null && (!_noteChecked || _noteWarning != null)) {
      return false;
    }
    final parent = _parent;
    if (parent != null && _summaryEditId != null) {
      final key = (parent.id, _summaryEditId!);
      return _summaryEditWarnings.containsKey(key) &&
          _summaryEditWarnings[key] == null;
    }
    return parent == null ? widget.idea != null : _historyPermitted(parent.id);
  }

  void _scheduleHistoryCheck() {
    final unknownParent =
        _parent != null && !_historyWarnings.containsKey(_parent!.id);
    final unknownEdit =
        _parent != null &&
        _summaryEditId != null &&
        !_summaryEditWarnings.containsKey((_parent!.id, _summaryEditId!));
    if ((_historyCurrent && !unknownParent && !unknownEdit) ||
        _checkingHistory ||
        _historyCheckScheduled) {
      return;
    }
    _historyCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _historyCheckScheduled = false;
      if (mounted && !_checkingHistory) unawaited(_checkHistory());
    });
  }

  Future<void> _checkHistory() async {
    if (!mounted) return;
    final token = ++_historyToken, scope = widget.session.scopeRevision();
    final rows = <int, IdeaRun>{for (final row in _runs) row.id: row};
    final selectedParent = _parent;
    if (selectedParent != null) {
      rows[selectedParent.id] = selectedParent;
    }
    setState(() {
      if (_historyScope != scope) _revealedHistory.clear();
      _historyScope = scope;
      _checkingHistory = true;
      _noteChecked = false;
      _historyWarnings.clear();
      _summaryEditWarnings.clear();
    });
    bool current() =>
        mounted &&
        token == _historyToken &&
        scope == widget.session.scopeRevision();
    try {
      final note = _latestNote ?? widget.idea;
      final warning = note == null
          ? null
          : await _historyAccess.noteWarning(note, cancelled: () => !current());
      if (!current()) return;
      setState(() {
        _noteWarning = warning;
        _noteChecked = true;
      });
      for (final row in rows.values) {
        final reason = await _historyAccess.runWarning(
          row,
          cancelled: () => !current(),
        );
        if (!current()) return;
        setState(() {
          _historyWarnings[row.id] = reason;
          _displaySnapshots[row.id] = historyDisplaySnapshot(
            row,
            readerEditOriginVerified: reason == null,
          );
        });
      }
      final editId = _summaryEditId;
      if (selectedParent != null && editId != null) {
        final reason = await _historyAccess.summaryEditWarning(
          selectedParent,
          editId,
          cancelled: () => !current(),
        );
        if (!current()) return;
        setState(
          () => _summaryEditWarnings[(selectedParent.id, editId)] = reason,
        );
      }
    } finally {
      if (mounted && token == _historyToken) {
        setState(() => _checkingHistory = false);
      }
    }
  }

  Future<void> _revealHistory(int id) async {
    final scope = widget.session.scopeRevision();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('查看可能含剧透的旧历史？'),
        content: const SingleChildScrollView(
          child: Text('旧记录可能含当前允许范围以后的剧情，或使用了旧设置。查看不会改变已读范围；新的 AI 请求仍按当前范围验证。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('仍然查看'),
          ),
        ],
      ),
    );
    if (accepted == true &&
        mounted &&
        _historyCurrent &&
        scope == widget.session.scopeRevision()) {
      setState(() => _revealedHistory.add(id));
    }
  }

  Widget _historyPlaceholder(int id, {String? warning}) => Padding(
    padding: const EdgeInsets.all(12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          warning ??
              (!_historyCurrent || !_historyWarnings.containsKey(id)
                  ? '正在核对历史来源…'
                  : _historyWarnings[id] ?? '历史内容默认折叠'),
        ),
        TextButton(
          key: ValueKey('reveal-history-$id'),
          onPressed: _historyCurrent ? () => _revealHistory(id) : null,
          child: const Text('查看历史 · 可能含剧透'),
        ),
      ],
    ),
  );

  Future<void> _tags() async {
    if (widget.session.busy) return;
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => IdeaEditorPage(
          repository: widget.repository,
          idea: _latestNote ?? widget.idea!,
          onSource: widget.onSource,
          contextAccess: IdeaAttachmentAccess(
            widget.session.ai,
            checkSource: widget.session.checkSource,
            scopeRevision: widget.session.scopeRevision,
          ),
        ),
      ),
    );
    if (changed == true && mounted) {
      await _work(() async {
        final note = await widget.repository.byId(widget.idea!.id);
        if (mounted && note != null) {
          setState(() {
            _latestNote = note;
            _labels = note.tags;
          });
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkHistory());
    } else {
      _timer?.cancel();
      unawaited(_saveDraft(_input.text));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.session.removeListener(_changed);
    _timer?.cancel();
    unawaited(_saveDraft(_input.text));
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session, note = _latestNote ?? widget.idea;
    _scheduleHistoryCheck();
    return PaperPage(
      appBar: AppBar(
        title: Text(note == null ? '灵感总结' : '点子与讨论'),
        actions: [
          if (note != null)
            IconButton(
              tooltip: '编辑点子',
              onPressed: s.busy || note.deleted ? null : _tags,
              icon: const Icon(Icons.edit_outlined),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: NotificationListener<UserScrollNotification>(
              onNotification: (n) {
                if (n.direction == ScrollDirection.forward) _follow = false;
                return false;
              },
              child: ListView(
                controller: _scroll,
                padding: const EdgeInsets.all(16),
                children: [
                  if (note != null) ...[
                    Text(
                      '${note.bookTitle} · 原始点子 #${note.id}',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (note.title.isNotEmpty)
                      Text(
                        note.title,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    Text(
                      '创建：${note.created}${note.updated.isEmpty ? '' : '\n修改：${note.updated}'}',
                    ),
                    if (note.deleted)
                      const Text('此点子已删除，保留历史供查看；请在点子库恢复后继续讨论。'),
                    SelectableText(
                      note.body,
                      style: const TextStyle(fontSize: 16, height: 1.65),
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final tag in _labels) Chip(label: Text(tag)),
                      ],
                    ),
                    if (note.excerpt.isNotEmpty)
                      ExpansionTile(
                        title: Text('带入的 AI 解读 · #${note.explanationId}'),
                        children: [
                          if (_excerptVisible)
                            AiMarkdown(data: note.excerpt)
                          else
                            _historyPlaceholder(
                              -note.id,
                              warning: _historyCurrent && _noteChecked
                                  ? _noteWarning
                                  : '正在核对历史来源…',
                            ),
                        ],
                      ),
                    if (note.attachments.isNotEmpty)
                      IdeaContextEditor(
                        bookId: note.bookId,
                        access: _contextAccess(note.bookId),
                        attachments: note.attachments,
                        onSource: widget.onSource,
                      ),
                    const SizedBox(height: 8),
                    const Text('原始点子保留；补充想法可写在下方，或返回新建另一条点子。'),
                    TextButton(
                      onPressed:
                          s.busy ||
                              note.deleted ||
                              !_historyCurrent ||
                              !_noteChecked ||
                              _noteWarning != null
                          ? null
                          : () {
                              _parent = null;
                              _replyIdentity = const ReplyDraftIdentity();
                              _unavailableParentId = null;
                              _selectionEdited = true;
                              _suppressDefaultParent = true;
                              _work(() => s.discuss(note));
                            },
                      child: const Text('从原始点子开始讨论'),
                    ),
                  ] else ...[
                    Text(
                      '本书灵感总结 · 原始点子保留',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const Text('每次最多 20 条、原始文本合计最多 24000 字符；超出时请分批总结。'),
                  ],
                  if (s.quotaNotice.isNotEmpty) Text(s.quotaNotice),
                  if (_runs.isEmpty && !s.busy)
                    const Padding(
                      padding: EdgeInsets.all(16),
                      child: Text('还没有 AI 记录。仅保存的点子不消耗 token。'),
                    ),
                  for (final run in _runs.reversed)
                    Card(
                      child: ExpansionTile(
                        key: ValueKey(run.id),
                        initiallyExpanded: run.id == _runs.first.id,
                        title: Text(
                          '#${run.id} · ${explanationStatus(s.current?.id == run.id ? s.status : run.status)} · ${run.model}',
                        ),
                        children: [
                          if (!_historyVisible(run.id)) ...[
                            _historyPlaceholder(run.id),
                            if (run.kind == 'summary')
                              TextButton(
                                onPressed: s.busy || _checkingHistory
                                    ? null
                                    : () => _chooseSummaryEdit(run),
                                child: const Text('讨论最新整理稿'),
                              ),
                          ] else ...[
                            if (note != null &&
                                !ideaRunUsesCurrentNote(run, note))
                              const Padding(
                                padding: EdgeInsets.all(12),
                                child: Text('点子已修改 · 此讨论保留生成时的旧快照。'),
                              ),
                            Padding(
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (run.parentId != null)
                                    Text('接续 #${run.parentId}'),
                                  Text('问题：${run.question}'),
                                  if (run.kind == 'summary' &&
                                      _displaySnapshots[run
                                              .id]?['readerEditOnly'] ==
                                          true)
                                    const Text('从读者整理稿重新讨论；旧 AI 原稿已清理。'),
                                  if (run.kind == 'summary' &&
                                      _displaySnapshots[run
                                              .id]!['summaryEdit'] !=
                                          null)
                                    ExpansionTile(
                                      title: Text(
                                        '本次采用的整理稿 #${_displaySnapshots[run.id]!['summaryEdit']['id']}',
                                      ),
                                      children: [
                                        const Text('读者主观编辑，保留当时的快照，不作为原文证据。'),
                                        AiMarkdown(
                                          data:
                                              _displaySnapshots[run
                                                      .id]!['summaryEdit']['body']
                                                  as String,
                                        ),
                                      ],
                                    ),
                                  if (run.kind == 'summary')
                                    ExpansionTile(
                                      title: const Text('本次原始点子快照'),
                                      children: [
                                        for (final raw
                                            in _displaySnapshots[run
                                                    .id]!['notes']
                                                as List)
                                          Padding(
                                            padding: const EdgeInsets.all(12),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  '原始点子 #${raw['id']} · 来源书 #${raw['book']}',
                                                ),
                                                SelectableText(
                                                  raw['body'] as String,
                                                ),
                                                if ((raw['attachments']
                                                                as List? ??
                                                            const [])
                                                        .isNotEmpty &&
                                                    raw['book'] is int)
                                                  IdeaContextEditor(
                                                    bookId: raw['book'] as int,
                                                    access: _contextAccess(
                                                      raw['book'] as int,
                                                      detached: true,
                                                    ),
                                                    attachments:
                                                        IdeaAttachment.decode(
                                                          raw['attachments'],
                                                          ownerBookId:
                                                              raw['book']
                                                                  as int,
                                                        ),
                                                    onSource: widget.onSource,
                                                  ),
                                                if ((raw['excerpt'] as String)
                                                    .isNotEmpty)
                                                  SelectableText(
                                                    '引述的 AI 解读：${raw['excerpt']}',
                                                  ),
                                              ],
                                            ),
                                          ),
                                      ],
                                    ),
                                  AiMarkdown(
                                    data: s.current?.id == run.id
                                        ? s.content
                                        : run.content,
                                  ),
                                  if ((s.current?.id == run.id
                                          ? s.error
                                          : run.error)
                                      .isNotEmpty)
                                    Text(
                                      s.current?.id == run.id
                                          ? s.error
                                          : run.error,
                                      style: TextStyle(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .error,
                                      ),
                                    ),
                                  if ((s.current?.id == run.id
                                          ? s.usage
                                          : run.usage) !=
                                      null)
                                    Text(
                                      '接口报告 ${s.current?.id == run.id ? s.usage : run.usage} token',
                                    ),
                                  Wrap(
                                    spacing: 8,
                                    children: [
                                      TextButton(
                                        onPressed:
                                            s.busy || (note?.deleted ?? false)
                                            ? null
                                            : () => _work(
                                                () => s.regenerate(run),
                                              ),
                                        child: const Text('重新生成 · 保留此版本'),
                                      ),
                                      if (run.kind == 'summary')
                                        TextButton(
                                          onPressed: s.busy
                                              ? null
                                              : () => Navigator.push(
                                                  context,
                                                  MaterialPageRoute<void>(
                                                    builder: (_) =>
                                                        SummaryEditorPage(
                                                          repository:
                                                              s.repository,
                                                          run: run,
                                                        ),
                                                  ),
                                                ),
                                          child: const Text('整理总结 · 保留原稿'),
                                        ),
                                      TextButton(
                                        onPressed:
                                            s.busy ||
                                                (note?.deleted ?? false) ||
                                                !_historyPermitted(run.id) ||
                                                (note == null &&
                                                    (run.status == 'running' ||
                                                        run.content.isEmpty))
                                            ? null
                                            : () => setState(() {
                                                _parent = run;
                                                _replyIdentity =
                                                    ReplyDraftIdentity(
                                                      parentCreated:
                                                          run.created,
                                                    );
                                                _summaryEditId = null;
                                                _unavailableParentId = null;
                                                _unavailableEditId = null;
                                                _selectionEdited = true;
                                                _suppressDefaultParent = false;
                                                unawaited(
                                                  _saveDraft(_input.text),
                                                );
                                              }),
                                        child: const Text('从此回答继续'),
                                      ),
                                      if (note == null)
                                        TextButton(
                                          onPressed:
                                              s.busy ||
                                                  _checkingHistory ||
                                                  run.status == 'running'
                                              ? null
                                              : () => _chooseSummaryEdit(run),
                                          child: const Text('讨论最新整理稿'),
                                        ),
                                      TextButton(
                                        onPressed: () => copyTextForUser(
                                          context,
                                          s.current?.id == run.id
                                              ? s.content
                                              : run.content,
                                        ),
                                        child: const Text('复制 Markdown'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  Wrap(
                    children: [
                      if (_page > 0)
                        TextButton(
                          onPressed: () => _load(page: _page - 1),
                          child: const Text('较新的记录'),
                        ),
                      if (_runs.length == 20)
                        TextButton(
                          onPressed: () {
                            if (_cursors.length <= _page + 1) {
                              _cursors.add(_runs.last.id);
                            } else {
                              _cursors[_page + 1] = _runs.last.id;
                            }
                            _load(page: _page + 1);
                          },
                          child: const Text('较早的记录'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (_error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_error, maxLines: 3),
            ),
          if (s.busy)
            Wrap(
              children: [
                TextButton(
                  onPressed: () => s.stop(),
                  child: const Text('停止生成'),
                ),
                if (!_follow)
                  TextButton(
                    onPressed: () => setState(() => _follow = true),
                    child: const Text('跟随输出'),
                  ),
              ],
            ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    note == null
                        ? (_parent == null
                              ? '选择一条总结后可继续讨论'
                              : '接续总结 #${_parent!.id} · ${_summaryEditId == null ? 'AI 原稿' : '整理稿 #$_summaryEditId'}（最近 12 条前文）')
                        : _parent == null
                        ? '新的讨论 · 仅使用原始点子'
                        : '接续回答 #${_parent!.id}（所选分支，最近 12 条前文）',
                  ),
                  if (!_maySend &&
                      _parent != null &&
                      _historyWarnings.containsKey(_parent!.id))
                    const Text(
                      '所选来源不符合当前范围，不能用于新请求。可核对旧历史或从原始点子重新生成。',
                      key: ValueKey('history-send-blocked'),
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('idea-question'),
                          controller: _input,
                          maxLength: 2000,
                          minLines: 1,
                          maxLines: 3,
                          decoration: InputDecoration(
                            hintText: note == null ? '针对所选总结或整理稿追问' : '补充想法或追问',
                            counterText: '',
                          ),
                          onChanged: (_) {
                            _inputEdited = true;
                            _timer?.cancel();
                            _timer = Timer(
                              const Duration(milliseconds: 500),
                              () => _saveDraft(_input.text),
                            );
                          },
                        ),
                      ),
                      IconButton(
                        tooltip: note == null ? '发送总结追问' : '发送点子追问',
                        onPressed:
                            s.busy ||
                                (note?.deleted ?? false) ||
                                (note == null && _parent == null) ||
                                !_maySend
                            ? null
                            : _send,
                        icon: const Icon(Icons.send),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
