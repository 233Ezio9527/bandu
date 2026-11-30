import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../analysis/controller.dart';
import '../core/read_scope.dart';
import '../core/text_blocks.dart';
import '../data/reader_store.dart';

class AnalysisResultsPage extends StatefulWidget {
  const AnalysisResultsPage({
    super.key,
    required this.controller,
    required this.job,
    required this.canDisplay,
    this.scopeChanges,
    this.onSource,
  });
  final AnalysisController controller;
  final StoredAnalysisJob job;
  final Future<bool> Function(SourceSelection) canDisplay;
  final Listenable? scopeChanges;
  final void Function(SourceSelection)? onSource;
  @override
  State<AnalysisResultsPage> createState() => _AnalysisResultsPageState();
}

class _Result {
  const _Result(this.output, this.source, this.allowed, this.facts);
  final StoredAnalysisOutput output;
  final SourceSelection source;
  final bool allowed;
  final List<Map<String, Object?>> facts;
}

class _AnalysisResultsPageState extends State<AnalysisResultsPage> {
  List<_Result> _items = [];
  bool _loading = true, _more = false;
  String? _error;
  int _epoch = 0;
  Timer? _refresh;
  @override
  void initState() {
    super.initState();
    widget.scopeChanges?.addListener(_scopeChanged);
    widget.controller.addListener(_changed);
    _load();
  }

  @override
  void dispose() {
    _epoch++;
    _refresh?.cancel();
    widget.scopeChanges?.removeListener(_scopeChanged);
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _scopeChanged() {
    _refresh?.cancel();
    _refresh = null;
    setState(() {
      _items = [];
      _loading = true;
    });
    _load();
  }

  void _changed() {
    _refresh ??= Timer(const Duration(milliseconds: 500), () {
      _refresh = null;
      if (mounted) _load();
    });
  }

  Future<void> _load({bool more = false}) async {
    final epoch = ++_epoch, store = widget.controller.store;
    try {
      final before = more && _items.isNotEmpty ? _items.last.output.id : null;
      final rows = await store
          .customSelect(
            '''SELECT o.* FROM analysis_outputs o
        JOIN analysis_segments s ON s.id=o.segment_id WHERE s.job_id=?
        ${before == null ? '' : 'AND o.id<?'} ORDER BY o.id DESC LIMIT 20''',
            variables: [
              Variable(widget.job.id),
              if (before != null) Variable(before),
            ],
          )
          .get();
      final policy = await store.filterPolicy(widget.job.bookId),
          options = await store.analysisOptions(widget.job.bookId);
      final items = <_Result>[];
      for (final row in rows) {
        final output = StoredAnalysisOutput(row), json = output.source;
        final source = SourceSelection(
          json['bookId'] as int,
          json['start'] as int,
          json['end'] as int,
          json['text'] as String,
          hidden: [
            for (final range in json['hidden'] as List)
              SourceRange(range[0] as int, range[1] as int),
          ],
        );
        final allowed =
            options.revision == widget.job.revision &&
            policy.version == widget.job.source['filterVersion'] &&
            await widget.canDisplay(source);
        final facts = allowed
            ? await store
                  .customSelect(
                    'SELECT kind,name,body,quote,inferred FROM analysis_facts WHERE output_id=? ORDER BY ordinal LIMIT 8',
                    variables: [Variable(output.id)],
                  )
                  .get()
            : const [];
        items.add(
          _Result(output, source, allowed, [
            for (final fact in facts) fact.data,
          ]),
        );
      }
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _items = more ? [..._items, ...items] : items;
        _loading = false;
        _more = rows.length == 20;
        _error = null;
      });
    } catch (error) {
      if (mounted && epoch == _epoch) {
        setState(() {
          _loading = false;
          _error = '$error';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(
      title: const Text('解析资料与历史版本'),
      actions: [
        IconButton(
          tooltip: '刷新资料',
          onPressed: () => _load(),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: _items.length + 2,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '每条资料都保留整段原文作为依据。引文匹配只能验证出处，不能保证 AI 的理解正确；“推测”需要后续阅读验证。',
                    ),
                    if (_error != null)
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    if (_items.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(20),
                        child: Text('还没有解析输出。'),
                      ),
                  ],
                );
              }
              if (index == _items.length + 1) {
                return _more
                    ? TextButton(
                        onPressed: () => _load(more: true),
                        child: const Text('加载更早版本'),
                      )
                    : const SizedBox(height: 20);
              }
              final item = _items[index - 1], output = item.output;
              return Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '版本 #${output.id} · 原文 [${item.source.start}, ${item.source.end}) · ${output.status}',
                      ),
                      if (!item.allowed)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 16),
                          child: Text('资料依据不在当前允许范围，或原文／过滤设置已变化。内容已隐藏。'),
                        )
                      else ...[
                        if (output.status == 'complete')
                          SelectableText(output.summary)
                        else ...[
                          const Text('未应用的部分输出'),
                          SelectableText(output.content),
                        ],
                        if (output.error.isNotEmpty) Text(output.error),
                        for (final fact in item.facts)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${fact['kind']} · ${fact['name']}${fact['inferred'] == 1 ? '（推测）' : ''}',
                                ),
                                SelectableText('${fact['body']}'),
                                SelectableText('原文：“${fact['quote']}”'),
                              ],
                            ),
                          ),
                        TextButton(
                          onPressed: widget.onSource == null
                              ? null
                              : () => widget.onSource!(item.source),
                          child: const Text('回到原文'),
                        ),
                        ExpansionTile(
                          title: const Text('本次模型与请求设置'),
                          children: [
                            SelectableText(
                              const JsonEncoder.withIndent('  ').convert({
                                'profile': output.profile,
                                'settings': output.settings,
                                'usage': output.usage,
                              }),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
  );
}
