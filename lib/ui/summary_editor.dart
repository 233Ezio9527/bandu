import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../data/library_files.dart';
import '../ideas/summary_export.dart';

import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../data/reader_store.dart';
import '../core/draft_write_queue.dart';
import '../ideas/repository.dart';
import 'ai_markdown.dart';

class SummaryEditorPage extends StatefulWidget {
  const SummaryEditorPage({
    super.key,
    required this.repository,
    required this.run,
  });
  final IdeaRepository repository;
  final IdeaRun run;
  @override
  State<SummaryEditorPage> createState() => _SummaryEditorPageState();
}

class _SummaryEditorPageState extends State<SummaryEditorPage>
    with WidgetsBindingObserver {
  final _body = TextEditingController();
  List<SummaryEditPreview> _history = [];
  final _cursors = <int?>[null];
  int _page = 0, _historyGeneration = 0;
  bool _loading = true, _saving = false, _allowPop = false, _ready = false;
  bool _committing = false;
  String _error = '', _notice = '';
  Timer? _timer;
  ReaderStore get store => widget.repository.store;
  String get _draftKey => 'idea-draft:summary-edit:${widget.run.id}';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final owner = store, runId = widget.run.id;
      final loaded = await DraftIoQueue.run(
        owner,
        _draftKey,
        () async => (
          latest: await owner.latestSummaryEdit(runId),
          draft: await owner.summaryDraft(runId),
          history: await owner.summaryEdits(runId),
        ),
      );
      if (!mounted) return;
      final latest = loaded.latest,
          draft = loaded.draft,
          history = loaded.history;
      setState(() {
        _body.text = draft ?? latest?.body ?? widget.run.content;
        _history = history;
        _loading = false;
        _ready = true;
        _notice = draft != null ? '已恢复未保存的整理草稿' : '';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _persist() {
    _timer?.cancel();
    final text = _body.text;
    final owner = store, runId = widget.run.id;
    return DraftIoQueue.run(
      owner,
      _draftKey,
      () => owner.saveSummaryDraft(runId, text),
    );
  }

  void _changed(String value) {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), () {
      unawaited(
        _persist().catchError((Object e) {
          if (mounted) setState(() => _error = '草稿保存失败：$e');
        }),
      );
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _ready && !_saving) {
      unawaited(
        _persist().catchError((Object e) {
          if (mounted) setState(() => _error = '草稿保存失败：$e');
        }),
      );
    }
  }

  Future<void> _leave() async {
    if (_saving) return;
    try {
      if (_ready) await _persist();
      if (mounted) {
        setState(() => _allowPop = true);
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) setState(() => _error = '草稿保存失败，页面已保留：$e');
    }
  }

  Future<void> _save() async {
    _historyGeneration++;
    _timer?.cancel();
    setState(() {
      _saving = true;
      _error = '';
    });
    _committing = true;
    try {
      final text = _body.text;
      final owner = store, runId = widget.run.id;
      // Draft write, explicit canonical save/clear and its history snapshot
      // form one operation before a reopened editor can read this domain.
      final saved = await DraftIoQueue.run(owner, _draftKey, () async {
        await owner.saveSummaryDraft(runId, text);
        final edit = await owner.saveSummaryEdit(runId, text);
        return (edit: edit, history: await owner.summaryEdits(runId));
      });
      final edit = saved.edit, history = saved.history;
      if (mounted) {
        setState(() {
          _body.text = edit.body;
          _history = history;
          _page = 0;
          _cursors
            ..clear()
            ..add(null);
          _notice = '已保存整理版本 #${edit.id}，AI 原稿与原始点子保留';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      _committing = false;
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _historyPage(int page) async {
    final generation = ++_historyGeneration;
    try {
      final rows = await store.summaryEdits(
        widget.run.id,
        before: _cursors[page],
      );
      if (mounted && generation == _historyGeneration) {
        setState(() {
          _history = rows;
          _page = page;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _use(int id) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final edit = await store.summaryEdit(id);
      if (edit == null) throw StateError('版本已不存在');
      if (mounted) {
        setState(() {
          _body.text = edit.body;
          _notice = '已载入版本 #$id，保存后形成新的整理版本';
        });
      }
      await _persist();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _exportPdf() async {
    setState(() {
      _saving = true;
      _error = '';
    });
    Directory? work;
    try {
      await _persist();
      final font = await rootBundle.load(
        'assets/fonts/BanduReportSC-Regular.ttf',
      );
      work = await Directory.systemTemp.createTemp('bandu-summary-export-');
      final file = await exportSummaryPdf(
        store,
        work,
        widget.run.id,
        font.buffer.asUint8List(font.offsetInBytes, font.lengthInBytes),
      );
      final saved = await saveGeneratedFile(file);
      if (mounted) {
        setState(
          () => _notice = saved
              ? 'PDF 已导出，包含原稿、原始快照及全部已保存整理版本'
              : '已取消导出；草稿与旧版本保留',
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      try {
        if (work != null) await work.delete(recursive: true);
      } catch (_) {
        if (mounted) setState(() => _error = '导出临时文件清理失败，可稍后在存储管理中处理');
      } finally {
        if (mounted) setState(() => _saving = false);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    if (_ready && !_committing) {
      unawaited(_persist().catchError((Object _) {}));
    }
    _body.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop) unawaited(_leave());
    },
    child: PaperPage(
      appBar: AppBar(title: const Text('整理灵感总结')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      const Text(
                        '人工整理单独保存为版本，不覆盖 AI 原稿、生成快照或原始点子。草稿自动保存在本机，不调用 AI。',
                      ),
                      ExpansionTile(
                        title: const Text('查看 AI 原稿'),
                        children: [AiMarkdown(data: widget.run.content)],
                      ),
                      TextField(
                        key: const ValueKey('summary-edit-body'),
                        controller: _body,
                        enabled: !_saving && _ready,
                        minLines: 8,
                        maxLines: 16,
                        maxLength: summaryEditMaxUnits,
                        onChanged: _changed,
                        decoration: const InputDecoration(
                          labelText: '整理稿（Markdown）',
                        ),
                      ),
                      FilledButton(
                        onPressed: _saving || !_ready ? null : _save,
                        child: const Text('保存整理版本'),
                      ),
                      TextButton(
                        onPressed: _saving || !_ready ? null : _exportPdf,
                        child: const Text('导出 PDF · 原稿与已保存版本'),
                      ),
                      const SizedBox(height: 16),
                      const Text('整理版本历史'),
                      if (_history.isEmpty) const Text('尚无整理版本'),
                      for (final edit in _history)
                        ListTile(
                          title: Text('#${edit.id} · ${edit.created}'),
                          subtitle: Text(
                            edit.preview,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: TextButton(
                            onPressed: _saving ? null : () => _use(edit.id),
                            child: const Text('载入'),
                          ),
                        ),
                      Wrap(
                        children: [
                          if (_page > 0)
                            TextButton(
                              onPressed: () => _historyPage(_page - 1),
                              child: const Text('较新的版本'),
                            ),
                          if (_history.length == 20)
                            TextButton(
                              onPressed: () {
                                if (_cursors.length <= _page + 1) {
                                  _cursors.add(_history.last.id);
                                } else {
                                  _cursors[_page + 1] = _history.last.id;
                                }
                                unawaited(_historyPage(_page + 1));
                              },
                              child: const Text('较早的版本'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (_saving) const LinearProgressIndicator(),
                if (_error.isNotEmpty || _notice.isNotEmpty)
                  SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        _error.isNotEmpty ? _error : _notice,
                        maxLines: 4,
                      ),
                    ),
                  ),
              ],
            ),
    ),
  );
}
