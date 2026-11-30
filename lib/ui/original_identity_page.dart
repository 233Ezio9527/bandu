import 'dart:io';

import 'package:flutter/material.dart';

import 'paper_page.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import '../core/ingest_worker.dart';
import '../data/library_files.dart';
import '../data/original_identity.dart';
import '../data/reader_store.dart';

typedef VerifyLegacyOriginals = Future<int> Function({
  bool Function()? cancelled,
  void Function(OriginalIdentityProgress)? onProgress,
  void Function(OriginalIdentityIssue)? onUnavailable,
});

class OriginalIdentityPage extends StatefulWidget {
  const OriginalIdentityPage({
    super.key,
    required this.store,
    required this.originals,
    this.verifyLegacy,
  });
  final ReaderStore store;
  final Directory originals;
  final VerifyLegacyOriginals? verifyLegacy;
  @override
  State<OriginalIdentityPage> createState() => _OriginalIdentityPageState();
}

class _OriginalIdentityPageState extends State<OriginalIdentityPage>
    with WidgetsBindingObserver {
  bool _working = false, _cancelled = false, _paused = false;
  String _message = '';
  OriginalIdentityProgress? _progress;
  final _issues = <OriginalIdentityIssue>[];
  final _clock = Stopwatch()..start();
  var _lastUpdate = -1000, _issueCount = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _cancelled = true;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (defaultTargetPlatform == TargetPlatform.android &&
        state != AppLifecycleState.resumed &&
        _working) {
      _cancelled = true;
    }
  }

  void _update(OriginalIdentityProgress progress) {
    if (!mounted) return;
    final now = _clock.elapsedMilliseconds;
    if (now - _lastUpdate < 100 &&
        progress.done != progress.total &&
        !(progress.bytesRead == 0 && progress.done % 20 == 0)) {
      return;
    }
    _lastUpdate = now;
    setState(() => _progress = progress);
  }

  Future<void> _start() async {
    if (_working) return;
    setState(() {
      _working = true;
      _cancelled = false;
      _paused = false;
      _message = '正在准备核对…';
      _progress = null;
      _issues.clear();
      _issueCount = 0;
      _lastUpdate = -1000;
    });
    try {
      final verify =
          widget.verifyLegacy ??
          OriginalIdentity(widget.store, widget.originals).fillLegacy;
      final unavailable = await verify(
        cancelled: () => _cancelled,
        onProgress: _update,
        onUnavailable: (issue) {
          _issueCount++;
          if (_issues.length < 20) _issues.add(issue);
        },
      );
      if (mounted) {
        setState(
          () => _message = unavailable == 0
              ? '核对完成。文件识别信息已保存，原文和阅读记录保持不变。'
              : '本轮核对完成，有 $unavailable 项暂无法关联；原文和旧记录保留。',
        );
      }
    } on ImportCancelled {
      if (mounted) {
        setState(() {
          _paused = true;
          _message = '已暂停。已完成的核对信息保留，继续需手动点击。';
        });
      }
    } catch (_) {
      if (mounted) setState(() => _message = '核对未完成，请检查文件与可用空间后重试。原文和旧记录保留。');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_working,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('核对旧书文件'),
        automaticallyImplyLeading: !_working,
      ),
      body: Column(
        children: [
          if (_working) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const Text(
                  '为旧版书籍补齐文件识别信息，帮助重复导入时找到原书。仅在本机读取文件，不调用 AI，不改变正文、阅读进度或已读范围。',
                ),
                const SizedBox(height: 12),
                const Text(
                  '可能逐本读取较大的原文件，可随时暂停；安卓切到后台会请求暂停，回来后需手动继续。已核对的文件会跳过。旧 EPUB、PDF、漫画目前可能无法自动关联，将保留原状并显示说明。',
                ),
                const SizedBox(height: 16),
                if (_message.isNotEmpty)
                  Text(
                    _message,
                    key: const ValueKey('original-identity-status'),
                  ),
                if (_progress case final progress?) ...[
                  Text('已处理 ${progress.done} / ${progress.total} 项'),
                  Text(progress.title),
                  if (progress.totalBytes > 0)
                    Text(
                      '${formatBytes(progress.bytesRead)} / ${formatBytes(progress.totalBytes)}',
                    ),
                ],
                if (_issues.isNotEmpty) ...[
                  const Divider(),
                  const Text('暂无法关联的书籍（最多显示前 20 项）'),
                  for (final issue in _issues)
                    ListTile(
                      title: Text(issue.title),
                      subtitle: Text(issue.reason),
                    ),
                  if (_issueCount > _issues.length)
                    Text('另有 ${_issueCount - _issues.length} 项，修复文件后可重新核对。'),
                ],
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Wrap(
                spacing: 12,
                children: [
                  FilledButton(
                    onPressed: _working ? null : _start,
                    child: Text(_paused ? '继续核对' : '开始核对'),
                  ),
                  OutlinedButton(
                    onPressed: _working && !_cancelled
                        ? () => setState(() {
                            _cancelled = true;
                          })
                        : null,
                    child: const Text('暂停核对'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
