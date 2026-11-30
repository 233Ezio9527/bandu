import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ideas/repository.dart';
import '../ai/repository.dart';
import '../ideas/attachment.dart';
import '../ideas/attachment_access.dart';
import '../ideas/revision_context.dart';
import '../ideas/edit_draft.dart';
import '../core/text_blocks.dart';
import 'idea_context_editor.dart';
import 'idea_context_picker.dart';

class IdeaEditorPage extends StatefulWidget {
  const IdeaEditorPage({
    super.key,
    required this.repository,
    required this.idea,
    this.contextAccess,
    this.onAddContext,
    this.onSource,
  });
  final IdeaRepository repository;
  final Idea idea;
  final IdeaAttachmentAccess? contextAccess;
  final Future<IdeaAttachment?> Function()? onAddContext;
  final Future<void> Function(SourceSelection)? onSource;
  @override
  State<IdeaEditorPage> createState() => _IdeaEditorPageState();
}

class _IdeaEditorPageState extends State<IdeaEditorPage>
    with WidgetsBindingObserver {
  late final _title = TextEditingController(text: widget.idea.title),
      _body = TextEditingController(text: widget.idea.body),
      _tags = TextEditingController(text: widget.idea.tags.join('，'));
  List<Map<String, Object?>> _revisions = [];
  final _cursors = <int?>[null];
  int _page = 0;
  int _historyToken = 0;
  bool _busy = false;
  bool _ready = false, _restoring = false, _restoreFailed = false;
  bool _applying = false, _edited = false, _hasDraft = false;
  bool _saved = false, _allowPop = false, _disposing = false;
  bool _writingDraft = false, _conflict = false, _draftSaveFailed = false;
  Timer? _draftTimer;
  int _draftEpoch = 0;
  int _pendingDraftWrites = 0;
  String _lastPersisted = '';
  late String _baseCreated = widget.idea.created,
      _baseUpdated = widget.idea.updated;
  String _error = '';
  String _notice = '';
  late List<IdeaAttachment> _attachments = List.of(widget.idea.attachments);
  late IdeaLegacyContext _legacy = (
    explanationId: widget.idea.explanationId,
    excerpt: widget.idea.excerpt,
  );
  late final _access =
      widget.contextAccess ??
      IdeaAttachmentAccess(
        AiRepository(widget.repository.store),
        checkSource: (source, settings) =>
            checkDetachedIdeaSource(widget.repository.store, source, settings),
      );
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    for (final field in [_title, _body, _tags]) {
      field.addListener(_editChanged);
    }
    _history();
    unawaited(_restoreDraft());
  }

  void _setFields(IdeaEditDraft value) {
    _applying = true;
    try {
      _title.text = value.title;
      _body.text = value.body;
      _tags.text = value.rawTags;
      _attachments = List.of(value.context.attachments);
      _legacy = value.context.legacy;
      _baseCreated = value.baseCreated;
      _baseUpdated = value.baseUpdated;
    } finally {
      _applying = false;
    }
  }

  IdeaEditDraft _fromIdea(Idea note) => IdeaEditDraft(
    baseCreated: note.created,
    baseUpdated: note.updated,
    title: note.title,
    body: note.body,
    rawTags: note.tags.join('，'),
    context: IdeaRevisionContext((
      explanationId: note.explanationId,
      excerpt: note.excerpt,
    ), note.attachments),
  );

  IdeaEditDraft _snapshot() => IdeaEditDraft(
    baseCreated: _baseCreated,
    baseUpdated: _baseUpdated,
    title: _title.text,
    body: _body.text,
    rawTags: _tags.text,
    context: IdeaRevisionContext(_legacy, List.of(_attachments)),
  );

  Future<void> _restoreDraft() async {
    if (_restoring || _busy) return;
    setState(() {
      _restoring = true;
      _restoreFailed = false;
      _error = '';
    });
    try {
      // Repository serializes reads behind writes from a previous route.
      final raw = await widget.repository.readEditDraft(widget.idea);
      final draft = IdeaEditDraft.decode(raw, bookId: widget.idea.bookId);
      final current = await widget.repository.byId(widget.idea.id);
      if (current == null ||
          current.bookId != widget.idea.bookId ||
          current.created != widget.idea.created ||
          draft != null && draft.baseCreated != current.created) {
        throw StateError('点子所属记录已变化，编辑草稿没有覆盖其他点子');
      }
      if (!mounted) return;
      setState(() {
        _setFields(draft ?? _fromIdea(current));
        _hasDraft = draft != null;
        _edited = false;
        _lastPersisted = draft?.encode() ?? '';
        _conflict = draft != null && draft.baseUpdated != current.updated;
        _notice = draft == null ? '' : '已恢复未保存的编辑草稿；原始点子尚未修改。';
        _ready = true;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _restoreFailed = true;
          _error = '编辑草稿读取失败，原草稿已保留：$error';
        });
      }
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  void _editChanged() {
    if (_applying || !_ready || _busy || _saved) return;
    _edited = true;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 400), () {
      unawaited(_persistDraft().catchError((Object _) {}));
    });
  }

  Future<void> _persistDraft({bool committing = false}) async {
    _draftTimer?.cancel();
    if (!_ready ||
        _restoreFailed ||
        _saved ||
        _busy && !committing ||
        !_edited && !_hasDraft) {
      return;
    }
    // Freeze all fields and owner before enqueuing, never read disposed/new
    // route controllers from a delayed database callback.
    final repository = widget.repository, owner = widget.idea;
    final encoded = _snapshot().encode();
    // A pending newer write can differ even when the reader has reverted to
    // the last persisted text. Enqueue that reversion behind the pending write.
    if (encoded == _lastPersisted && _pendingDraftWrites == 0) return;
    final epoch = ++_draftEpoch;
    _pendingDraftWrites++;
    if (mounted && !_disposing) setState(() => _writingDraft = true);
    try {
      await repository.saveEditDraft(owner, encoded);
      if (epoch == _draftEpoch && !_saved) {
        _lastPersisted = encoded;
        _hasDraft = true;
      }
      if (mounted && !_disposing && epoch == _draftEpoch) {
        setState(() {
          if (_draftSaveFailed) _error = '';
          _draftSaveFailed = false;
          _notice = '编辑草稿已保存；原始点子尚未修改。';
        });
      }
    } catch (error) {
      if (mounted && !_disposing && epoch == _draftEpoch) {
        setState(() {
          _error = '编辑草稿保存失败，请重试或先复制输入内容：$error';
          _draftSaveFailed = true;
        });
      }
      rethrow;
    } finally {
      _pendingDraftWrites--;
      if (mounted && !_disposing && epoch == _draftEpoch) {
        setState(() => _writingDraft = false);
      }
    }
  }

  Future<void> _leave() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _persistDraft(committing: true);
      if (mounted) {
        setState(() => _allowPop = true);
        Navigator.pop(context);
      }
    } catch (_) {
      // A normal back action keeps this page when a write failed. The previous
      // committed draft and the current editable text both remain available.
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _discardDraft() async {
    if (!_ready || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('丢弃编辑草稿？'),
        content: const Text('仅删除本条点子的未保存编辑，重新载入原始点子。已保存的点子、旧版本和 AI 讨论保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留草稿'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('丢弃草稿'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _draftTimer?.cancel();
    _draftEpoch++;
    setState(() => _busy = true);
    try {
      await widget.repository.deleteEditDraft(widget.idea);
      final current = await widget.repository.byId(widget.idea.id);
      if (current == null ||
          current.bookId != widget.idea.bookId ||
          current.created != widget.idea.created) {
        throw StateError('点子已不存在');
      }
      if (mounted) {
        setState(() {
          _setFields(_fromIdea(current));
          _edited = false;
          _hasDraft = false;
          _lastPersisted = '';
          _conflict = false;
          _draftSaveFailed = false;
          _notice = '编辑草稿已丢弃，原始点子保持原样。';
          _error = '';
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = '未能丢弃编辑草稿：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _history({int page = 0}) async {
    final token = ++_historyToken;
    try {
      final rows = await widget.repository.revisions(
        widget.idea.id,
        before: _cursors[page],
      );
      if (mounted && token == _historyToken) {
        setState(() {
          _revisions = rows;
          _page = page;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '旧版本读取失败');
    }
  }

  Future<void> _save() async {
    if (_busy || !_ready) return;
    final value = _snapshot();
    _draftTimer?.cancel();
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      await _persistDraft(committing: true);
      final current = await widget.repository.byId(widget.idea.id);
      if (current == null ||
          current.bookId != widget.idea.bookId ||
          current.created != _baseCreated) {
        throw StateError('原点子已不存在或所属身份已改变');
      }
      if (current.updated != _baseUpdated) {
        final confirmed = mounted
            ? await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  title: const Text('原点子已在其他位置更改'),
                  content: const Text(
                    '编辑草稿已保留。继续保存会把当前原点子保留为旧版本，再应用这份草稿；取消不修改点子。',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('保留草稿，暂不保存'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('保存草稿为新版本'),
                    ),
                  ],
                ),
              )
            : false;
        if (confirmed != true) return;
      }
      await widget.repository.saveEditedIdea(
        current,
        title: value.title,
        body: value.body,
        tags: IdeaRepository.tagsFrom(value.rawTags),
        attachments: value.context.attachments,
        legacyContext: value.context.legacy,
      );
      _saved = true;
      _draftEpoch++;
      if (mounted) {
        setState(() => _allowPop = true);
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addContext() async {
    if (_busy || !_ready) return;
    var added = false;
    setState(() => _busy = true);
    try {
      final item = widget.onAddContext == null
          ? await pickIdeaContext(
              context,
              bookId: widget.idea.bookId,
              access: _access,
            )
          : await widget.onAddContext!();
      if (!mounted || item == null) return;
      final next = IdeaAttachment.decode(
        [..._attachments.map((a) => a.toJson()), item.toJson()],
        ownerBookId: widget.idea.bookId,
        hasLegacy: _legacy.explanationId != null,
        legacyUnits: _legacy.excerpt.length,
      );
      setState(() {
        _attachments = next;
        _error = '';
      });
      added = true;
      // _busy still protects other controls until finally; mark this captured
      // context edit explicitly after releasing that guard.
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is StateError ? error.message : '上下文未加入，请重试',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
      if (added) _editChanged();
    }
  }

  void _loadRevision(Map<String, Object?> row) {
    if (!_ready || _busy) return;
    try {
      final context = IdeaRevisionContext.decode(
        row['context'],
        bookId: widget.idea.bookId,
      );
      final tags = (jsonDecode(row['tags']! as String) as List).join('，');
      setState(() {
        _applying = true;
        _title.text = row['title']! as String;
        _body.text = row['body']! as String;
        _tags.text = tags;
        if (context != null) {
          _attachments = List.of(context.attachments);
          _legacy = context.legacy;
        }
        _notice = context == null
            ? '此旧版本只有文字记录，附带上下文保持当前值。'
            : '已载入当时的文字与上下文，保存后生效。';
        _error = '';
        _applying = false;
      });
      _editChanged();
    } catch (_) {
      _applying = false;
      setState(() => _error = '旧版本无法完整载入，当前编辑内容已保留。');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && !_busy) {
      unawaited(_persistDraft().catchError((Object _) {}));
    }
  }

  @override
  void dispose() {
    _disposing = true;
    WidgetsBinding.instance.removeObserver(this);
    _draftTimer?.cancel();
    if (!_busy) unawaited(_persistDraft().catchError((Object _) {}));
    _title.dispose();
    _body.dispose();
    _tags.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop) unawaited(_leave());
    },
    child: PaperPage(
      appBar: AppBar(
        title: const Text('编辑点子'),
        actions: [
          IconButton(
            key: const ValueKey('discard-edit-idea-draft'),
            tooltip: '丢弃编辑草稿',
            onPressed: _ready && !_busy ? _discardDraft : null,
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            '编辑会自动保存为草稿，返回时保留草稿。只有“保存修改”才更新点子并保留修改前版本；已有 AI 讨论保持当时的快照。',
          ),
          if (_restoring) const LinearProgressIndicator(),
          if (_restoreFailed)
            TextButton(
              key: const ValueKey('retry-edit-idea-draft'),
              onPressed: _busy || _restoring ? null : _restoreDraft,
              child: const Text('重试读取编辑草稿'),
            ),
          if (_writingDraft) const Text('正在保存编辑草稿…'),
          if (_draftSaveFailed)
            TextButton(
              key: const ValueKey('retry-save-edit-idea-draft'),
              onPressed: _busy
                  ? null
                  : () async {
                      try {
                        await _persistDraft();
                      } catch (_) {
                        /* Keep text and prior draft. */
                      }
                    },
              child: const Text('重试保存编辑草稿'),
            ),
          if (_conflict) const Text('原点子已更改；恢复的编辑草稿没有自动覆盖当前点子。'),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('edit-idea-title'),
            controller: _title,
            enabled: _ready && !_busy,
            maxLength: 120,
            decoration: const InputDecoration(labelText: '标题（可选）'),
          ),
          TextField(
            key: const ValueKey('edit-idea-body'),
            controller: _body,
            enabled: _ready && !_busy,
            minLines: 4,
            maxLines: 10,
            maxLength: 8000,
            decoration: const InputDecoration(labelText: '点子内容'),
          ),
          TextField(
            key: const ValueKey('edit-idea-tags'),
            controller: _tags,
            enabled: _ready && !_busy,
            maxLength: 380,
            decoration: const InputDecoration(labelText: '标签，用逗号分隔'),
          ),
          const SizedBox(height: 16),
          IdeaContextEditor(
            onSource: widget.onSource,
            bookId: widget.idea.bookId,
            access: _access,
            attachments: _attachments,
            legacy: _legacy,
            enabled: _ready && !_busy,
            onAdd: _addContext,
            onRemove: (key) {
              setState(
                () => _attachments = _attachments
                    .where((a) => a.key != key)
                    .toList(),
              );
              _editChanged();
            },
            onRemoveLegacy: () {
              setState(() => _legacy = (explanationId: null, excerpt: ''));
              _editChanged();
            },
          ),
          if (_notice.isNotEmpty) Text(_notice),
          if (_error.isNotEmpty)
            Text(
              _error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          FilledButton(
            onPressed: _busy || !_ready ? null : _save,
            child: const Text('保存修改'),
          ),
          const SizedBox(height: 20),
          const Text('修改前的版本'),
          if (_revisions.isEmpty) const Text('尚无旧版本。'),
          for (final row in _revisions)
            ExpansionTile(
              key: ValueKey('idea-revision-${row['id']}'),
              title: Text('${row['created']} · ${row['title']}'),
              children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(row['body']! as String),
                ),
                TextButton(
                  onPressed: _busy || !_ready ? null : () => _loadRevision(row),
                  child: const Text('载入编辑框 · 保存后生效'),
                ),
              ],
            ),
          Wrap(
            children: [
              if (_page > 0)
                TextButton(
                  onPressed: () => _history(page: _page - 1),
                  child: const Text('较新的版本'),
                ),
              if (_revisions.length == 20)
                TextButton(
                  onPressed: () {
                    if (_cursors.length <= _page + 1) {
                      _cursors.add(_revisions.last['id']! as int);
                    } else {
                      _cursors[_page + 1] = _revisions.last['id']! as int;
                    }
                    _history(page: _page + 1);
                  },
                  child: const Text('较早的版本'),
                ),
            ],
          ),
        ],
      ),
    ),
  );
}
