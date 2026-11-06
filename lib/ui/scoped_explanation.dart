import 'package:flutter/material.dart';

import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;

import '../ai/models.dart';

/// Explicitly viewing an old answer never grants permission to reuse it as AI
/// evidence. A scope change folds it again, even during an ongoing stream.
class ScopedExplanation extends StatefulWidget {
  const ScopedExplanation({
    super.key,
    required this.value,
    required this.scopeKey,
    required this.child,
    this.check,
    this.scopeChanges,
  });
  final AiExplanation value;
  final Object? scopeKey;
  final Widget child;
  final Future<bool> Function(AiExplanation)? check;
  final Listenable? scopeChanges;
  @override
  State<ScopedExplanation> createState() => _ScopedExplanationState();
}

class _ScopedExplanationState extends State<ScopedExplanation> {
  bool? _allowed;
  bool _revealed = false;
  int _epoch = 0;
  Timer? _refresh;
  @override
  void initState() {
    super.initState();
    widget.scopeChanges?.addListener(_changed);
    _load();
  }

  @override
  void didUpdateWidget(ScopedExplanation old) {
    super.didUpdateWidget(old);
    if (old.scopeChanges != widget.scopeChanges) {
      old.scopeChanges?.removeListener(_changed);
      widget.scopeChanges?.addListener(_changed);
    }
    if (old.value.id != widget.value.id ||
        old.scopeKey != widget.scopeKey ||
        old.value.filterVersion != widget.value.filterVersion ||
        (old.check == null) != (widget.check == null) ||
        !listEquals(old.value.contextIds, widget.value.contextIds) ||
        !listEquals(old.value.recallSources, widget.value.recallSources) ||
        old.scopeChanges != widget.scopeChanges) {
      _refresh?.cancel();
      _revealed = false;
      _allowed = null;
      _load();
    }
  }

  void _changed() {
    if (!mounted || widget.check == null) {
      return;
    }
    _epoch++;
    _refresh?.cancel();
    setState(() {
      _allowed = null;
      _revealed = false;
    });
    // Visibility may change every frame. Hide immediately and check the final
    // scope after motion settles, rather than issuing queries for every pixel.
    _refresh = Timer(const Duration(milliseconds: 120), _load);
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    if (widget.check == null) {
      _allowed = true;
      return;
    }
    var allowed = false;
    try {
      allowed = await widget.check!(widget.value);
    } catch (_) {
      allowed = false;
    }
    if (mounted && epoch == _epoch) {
      setState(() => _allowed = allowed);
    }
  }

  @override
  void dispose() {
    _epoch++;
    _refresh?.cancel();
    widget.scopeChanges?.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_allowed == true || _revealed) {
      return widget.child;
    }
    if (_allowed == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Text('正在核对这条记录的允许范围…'),
      );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('这条旧记录可能超出当前允许范围，或使用了后来变化的规则。'),
            const Text('主动查看只展开原记录，不标记已读，也不扩大新的 AI 请求权限。'),
            TextButton.icon(
              onPressed: () => setState(() => _revealed = true),
              icon: const Icon(Icons.visibility_outlined),
              label: const Text('主动查看这条旧记录'),
            ),
          ],
        ),
      ),
    );
  }
}
