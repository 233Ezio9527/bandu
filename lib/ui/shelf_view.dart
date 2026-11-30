import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'window_appearance.dart';

import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:path/path.dart' as p;

import '../data/reader_store.dart';
import '../graph/relationship_graph.dart';
import '../data/shelf_repository.dart';
import '../data/shelf_view_preferences.dart';
import '../data/shelf_shortcut_preferences.dart';
import '../data/shelf_layout.dart';
import 'cover_image.dart';
import 'book_binding.dart';
import 'book_detail_dialog.dart';
import 'physical_bookshelf.dart';
import 'spine_image.dart';
import 'shelf_shortcut_settings.dart';

class ShelfView extends StatefulWidget {
  const ShelfView({
    super.key,
    required this.repository,
    required this.onOpen,
    required this.canMutate,
    this.onSample,
    this.headerActions,
    this.relationshipGraph,
    this.trash = false,
    this.onBusy,
    this.canContinueMutating,
  });
  final ShelfRepository repository;
  final Future<void> Function(BookEntry) onOpen;
  final bool Function() canMutate;
  final Future<void> Function(int)? onSample;
  final bool trash;
  final Widget? headerActions;
  final RelationshipGraphController Function(BookEntry book)? relationshipGraph;
  final ValueChanged<bool>? onBusy;
  final bool Function()? canContinueMutating;
  @override
  State<ShelfView> createState() => ShelfViewState();
}

class ShelfViewState extends State<ShelfView> {
  final _query = TextEditingController(), _tag = TextEditingController();
  ShelfPage _data = const ShelfPage([], 0);
  List<String> _groups = [];
  String? _group, _error;
  int _page = 0, _generation = 0;
  bool _loading = true, _changing = false, _preferencesReady = false;
  bool _list = false, _selecting = false;
  bool _realistic = true;
  bool _layoutReady = false;
  bool _detailsOpen = false;
  ShelfLayout _layout = ShelfLayout.initial();
  Map<int, String> _identities = {};
  late final _layouts = ShelfLayoutRepository(widget.repository);
  bool get _physical => _realistic && !_list && !_selecting && !widget.trash;
  ShelfOrder _order = ShelfOrder.manual;
  String? _contentType;
  final _selected = <int>{};
  late final _preferences = ShelfViewPreferences(widget.repository.root);
  late final _shortcuts = ShelfShortcutPreferences(widget.repository.root);
  ShelfShortcutSettings _shortcutSettings = const ShelfShortcutSettings();
  final _scroll = ScrollController();
  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    final settings = await _preferences.load();
    final shortcuts = await _shortcuts.load();
    if (!mounted) return;
    setState(() {
      _list = settings.list;
      _realistic = settings.realistic;
      _order = settings.order;
      _contentType = settings.contentType;
      _shortcutSettings = shortcuts;
      _preferencesReady = true;
    });
    await refresh();
  }

  Future<void> reloadShortcuts() async {
    final shortcuts = await _shortcuts.load();
    if (mounted) setState(() => _shortcutSettings = shortcuts);
  }

  void _savePreferences() {
    final settings = ShelfViewSettings(
      list: _list,
      realistic: _realistic,
      order: _order,
      contentType: _contentType,
    );
    // Enqueue every accepted choice immediately in the shared device queue;
    // a disposed route cannot hide a later local tail from the next load.
    unawaited(
      _preferences.save(settings).catchError((Object error) {
        if (mounted) setState(() => _error = '本机书架偏好保存失败，请检查文件权限');
      }),
    );
  }

  bool _canContinue() =>
      mounted && (widget.canContinueMutating?.call() ?? widget.canMutate());
  void _checkContinue() {
    if (!_canContinue()) throw const FormatException('书库状态已变化，请结束当前任务后重试');
  }

  Future<void> refresh({bool reset = false}) async {
    final token = ++_generation;
    if (reset) _page = 0;
    final requested = _page, query = _query.text, tag = _tag.text.trim();
    var group = _group, resolved = requested;
    setState(() => _loading = true);
    try {
      final groups = await widget.repository.groups();
      if (group != null && group.isNotEmpty && !groups.contains(group)) {
        group = null;
      }
      var data = await widget.repository.page(
        query: query,
        group: group,
        tag: tag,
        trash: widget.trash,
        page: requested,
        contentType: _contentType,
        order: _order,
      );
      if (data.books.isEmpty && requested > 0) {
        resolved = (data.total == 0 ? 0 : (data.total - 1) ~/ 24);
        data = await widget.repository.page(
          query: query,
          group: group,
          tag: tag,
          trash: widget.trash,
          page: resolved,
          contentType: _contentType,
          order: _order,
        );
      }
      final layout = await _layouts.load();
      final identities = await _layouts.identities(
        data.books.map((b) => b.book),
      );
      if (mounted && token == _generation) {
        setState(() {
          _data = data;
          _group = group;
          _page = resolved;
          _groups = groups;
          _layout = layout;
          _layoutReady = true;
          _identities = identities;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted && token == _generation) {
        setState(() {
          _layoutReady = false;
          _error = '书架读取失败，请重试；未覆盖已保存的摆放信息';
        });
      }
    } finally {
      if (mounted && token == _generation) setState(() => _loading = false);
    }
  }

  Future<bool> _confirm(String title, String message, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> _change(Future<void> Function() operation) async {
    if (_changing || !widget.canMutate()) return;
    setState(() => _changing = true);
    widget.onBusy?.call(true);
    try {
      await operation();
      await refresh();
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is FormatException
              ? e.message
              : '操作未完成，请检查输入、文件权限和可用空间',
        );
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_error!)));
      }
    } finally {
      widget.onBusy?.call(false);
      if (mounted) setState(() => _changing = false);
    }
  }

  Future<void> _edit(ShelfBook item) async {
    if (!widget.canMutate()) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => BookEditPage(
          repository: widget.repository,
          initial: item,
          canMutate: widget.canMutate,
          canContinueMutating: widget.canContinueMutating,
          onBusy: widget.onBusy,
          onChooseSpine: () => _spine(item),
        ),
      ),
    );
    if (mounted) await refresh();
  }

  Future<void> _showBookDetails(ShelfBook item) async {
    if (_detailsOpen || _changing || _loading || widget.trash) return;
    if (item.book.state != 'ready') return;
    _detailsOpen = true;
    try {
      final placement = _placement(item);
      final level = _layout.levels
          .where((level) => level.id == placement.shelfId)
          .firstOrNull;
      final series = _layout.series
          .where((series) => series.id == placement.seriesId)
          .firstOrNull;
      final read = await showBookDetailDialog(
        context,
        repository: widget.repository,
        book: item,
        shelfName: level?.name,
        seriesName: series?.name,
        pose: placement.pose,
        relationshipGraph: widget.relationshipGraph,
      );
      if (read && mounted && !_changing) {
        await widget.onOpen(item.book);
      }
    } finally {
      _detailsOpen = false;
    }
  }

  Future<void> _action(
    String action,
    ShelfBook item, {
    Map<int, BookPlacement> initialPlacements = const {},
    Map<String, ShelfSeries> initialSeries = const {},
  }) async {
    if (action.startsWith('pose:')) {
      final pose = BookPose.values.byName(action.substring(5));
      final placement = _placement(item);
      await _movePhysical(
        ShelfMove(
          bookId: item.book.id,
          shelfId: placement.shelfId,
          seriesId: placement.seriesId,
          pose: pose,
          beforeBookId: item.book.id,
          initialPlacements: initialPlacements,
          initialSeries: initialSeries,
          settledPlacements: initialPlacements,
          settledSeries: initialSeries,
        ),
      );
      return;
    }
    if (action == 'spine') {
      await _spine(item);
      return;
    }
    if (action == 'clearSpine') {
      await _change(() async {
        final key = _identities[item.book.id];
        if (key == null) return;
        final entries = {..._layout.books};
        entries[key] = _placement(item).copyWith(spineCover: '');
        await _saveLayout(
          _layout.copyWith(books: entries),
          canCommit: _canContinue,
        );
      });
      return;
    }
    if (action == 'leaveSeries') {
      final placement = _placement(item);
      await _movePhysical(
        ShelfMove(
          bookId: item.book.id,
          shelfId: placement.shelfId,
          initialPlacements: initialPlacements,
          initialSeries: initialSeries,
        ),
      );
      return;
    }
    if (action == 'edit') {
      await _edit(item);
      return;
    }
    if (action == 'cover') {
      await _change(
        () => chooseBookCover(
          widget.repository,
          item.book.id,
          context: context,
          canMutate: _canContinue,
        ),
      );
      return;
    }
    if (action == 'restore') {
      await _change(() => widget.repository.trash(item.book.id, false));
      return;
    }
    final purge = action == 'purge';
    if (!widget.canMutate()) return;
    if (await _confirm(
      purge ? '永久删除这本书？' : '移入回收站？',
      purge
          ? '《${item.book.title}》的全部保留原文版本、划线、设置、解释、点子及讨论会从当前书库永久删除，无法撤销。已有外部备份仍保留。'
          : '《${item.book.title}》会从书架和灵感总览隐藏，所有阅读及 AI 记录保留，可从回收站恢复。',
      purge ? '永久删除' : '移入回收站',
    )) {
      await _change(
        () => purge
            ? widget.repository.purge(item.book.id)
            : widget.repository.trash(item.book.id, true),
      );
    }
  }

  BookPlacement _placement(ShelfBook item) =>
      _layout.books[_identities[item.book.id]] ??
      BookPlacement(shelfId: _layout.levels.first.id, position: item.rank);

  String _poseLabel(BookPose pose) => switch (pose) {
    BookPose.upright => '竖放',
    BookPose.flat => '平放',
    BookPose.leanLeft => '向左倾斜',
    BookPose.leanRight => '向右倾斜',
  };

  Future<void> _saveLayout(ShelfLayout value, {bool Function()? canCommit}) {
    if (!_layoutReady) {
      throw const FormatException('书架布局尚未完整读取，未覆盖已保存的摆放信息');
    }
    return _layouts.save(
      value,
      canCommit: () => _layoutReady && (canCommit?.call() ?? _canContinue()),
    );
  }

  Future<void> _movePhysical(ShelfMove move) => _change(() async {
    _checkContinue();
    final key = _identities[move.bookId];
    if (key == null) throw const FormatException('书架内容已变化，请重新拖动');
    final next = moveShelfBook(
      _layout,
      identity: key,
      shelfId: move.shelfId,
      seriesId: move.seriesId,
      beforeIdentity: _identities[move.beforeBookId],
      pose: move.pose,
      x: move.x,
      y: move.y,
      initialPlacements: {
        for (final item in _data.books)
          if (_identities[item.book.id] case final String identity)
            identity: _placement(item),
        for (final entry in move.initialPlacements.entries)
          if (_identities[entry.key] case final String identity)
            identity: entry.value,
      },
      initialSeries: move.initialSeries,
    );
    await _saveLayout(
      _settledCoordinates(next, move.settledPlacements, move.settledSeries),
      canCommit: _canContinue,
    );
  });

  Future<void> _moveSeries(ShelfSeriesMove move) => _change(() async {
    _checkContinue();
    final next = moveShelfSeries(
      _layout,
      seriesId: move.seriesId,
      shelfId: move.shelfId,
      x: move.x,
      y: move.y,
      initialPlacements: {
        for (final entry in move.initialPlacements.entries)
          if (_identities[entry.key] case final String identity)
            identity: entry.value,
      },
      initialSeries: move.initialSeries,
    );
    await _saveLayout(
      _settledCoordinates(next, move.settledPlacements, move.settledSeries),
      canCommit: _canContinue,
    );
  });

  ShelfLayout _settledCoordinates(
    ShelfLayout layout,
    Map<int, BookPlacement> placements,
    Map<String, ShelfSeries> series,
  ) {
    final books = <String, BookPlacement>{};
    for (final entry in placements.entries) {
      final identity = _identities[entry.key];
      if (identity == null) {
        throw const FormatException('书架内容已变化，请重新放置书籍');
      }
      books[identity] = entry.value;
    }
    return applySettledShelfCoordinates(layout, books: books, series: series);
  }

  Future<String?> _namePrompt(String title, {String initial = ''}) =>
      showDialog<String>(
        context: context,
        builder: (_) => _ShelfNamePrompt(title: title, initial: initial),
      );

  Future<void> _renameShelf(String id) async {
    if (_changing || !widget.canMutate()) return;
    final level = _layout.levels.where((s) => s.id == id).firstOrNull;
    if (level == null) return;
    final name = await _namePrompt('书架层名称', initial: level.name);
    if (name == null || !mounted) return;
    await _change(
      () => _saveLayout(
        _layout.copyWith(
          levels: [
            for (final entry in _layout.levels)
              if (entry.id == id) entry.copyWith(name: name) else entry,
          ],
        ),
        canCommit: _canContinue,
      ),
    );
  }

  Future<void> _addShelf() async {
    if (_changing || !widget.canMutate()) return;
    final name = await _namePrompt(
      '新增书架层',
      initial: '书架 ${_layout.levels.length + 1}',
    );
    if (name == null || !mounted) return;
    await _change(
      () => _saveLayout(
        _layout.copyWith(
          levels: [
            ..._layout.levels,
            ShelfLevel(
              id: 's${DateTime.now().microsecondsSinceEpoch}',
              name: name,
            ),
          ],
        ),
        canCommit: _canContinue,
      ),
    );
  }

  Future<void> _createSeries(String shelfId) async {
    if (_changing || !widget.canMutate()) return;
    final name = await _namePrompt('创建系列');
    if (name == null || !mounted) return;
    await _change(
      () => _saveLayout(
        _layout.copyWith(
          series: [
            ..._layout.series,
            ShelfSeries(
              id: 'series${DateTime.now().microsecondsSinceEpoch}',
              shelfId: shelfId,
              name: name,
              position: _layout.series.length * 1024.0,
            ),
          ],
        ),
        canCommit: _canContinue,
      ),
    );
  }

  RelativeRect _menuPosition(Offset global) {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final point = overlay.globalToLocal(global);
    return RelativeRect.fromRect(
      Rect.fromLTWH(point.dx, point.dy, 1, 1),
      Offset.zero & overlay.size,
    );
  }

  Future<void> _bookMenu(
    ShelfBook item,
    Offset position, [
    Map<int, BookPlacement> initialPlacements = const {},
    Map<String, ShelfSeries> initialSeries = const {},
  ]) async {
    if (_changing) return;
    final selected = await showMenu<String>(
      context: context,
      position: _menuPosition(position),
      items: [
        if (!widget.trash) ...[
          for (final pose in BookPose.values)
            CheckedPopupMenuItem(
              value: 'pose:${pose.name}',
              checked: _placement(item).pose == pose,
              child: Text(_poseLabel(pose)),
            ),
          const PopupMenuDivider(),
          const PopupMenuItem(value: 'edit', child: Text('修改书籍信息')),
          const PopupMenuItem(value: 'cover', child: Text('修改封面')),
          const PopupMenuItem(value: 'spine', child: Text('修改书脊封面')),
          if (_placement(item).spineCover.isNotEmpty)
            const PopupMenuItem(value: 'clearSpine', child: Text('恢复默认书脊')),
          if (_placement(item).seriesId != null)
            const PopupMenuItem(value: 'leaveSeries', child: Text('移出系列')),
          const PopupMenuDivider(),
          const PopupMenuItem(value: 'trash', child: Text('移入回收站')),
        ] else ...[
          const PopupMenuItem(value: 'restore', child: Text('恢复到书架')),
          const PopupMenuItem(value: 'purge', child: Text('永久删除')),
        ],
      ],
    );
    if (selected != null && mounted) {
      await _action(
        selected,
        item,
        initialPlacements: initialPlacements,
        initialSeries: initialSeries,
      );
    }
  }

  Future<void> _shelfMenu(String id, Offset position) async {
    if (_changing || !widget.canMutate()) return;
    final choice = await showMenu<String>(
      context: context,
      position: _menuPosition(position),
      items: [
        const PopupMenuItem(value: 'series', child: Text('创建系列')),
        const PopupMenuItem(value: 'rename', child: Text('重命名这一层')),
        const PopupMenuItem(value: 'add', child: Text('新增书架层')),
        if (_layout.levels.length > 1)
          const PopupMenuItem(value: 'remove', child: Text('移除这一层（书籍移到第一层）')),
      ],
    );
    if (!mounted) return;
    switch (choice) {
      case 'series':
        await _createSeries(id);
      case 'rename':
        await _renameShelf(id);
      case 'add':
        await _addShelf();
      case 'remove':
        await _change(() async {
          final remaining = _layout.levels
              .where((level) => level.id != id)
              .toList();
          if (remaining.isEmpty) return;
          final target = remaining.first.id;
          await _saveLayout(
            _layout.copyWith(
              levels: remaining,
              series: [
                for (final series in _layout.series)
                  series.shelfId == id
                      ? series.copyWith(shelfId: target)
                      : series,
              ],
              books: {
                for (final entry in _layout.books.entries)
                  entry.key: entry.value.shelfId == id
                      ? entry.value.copyWith(shelfId: target)
                      : entry.value,
              },
            ),
            canCommit: _canContinue,
          );
        });
      case null:
        break;
    }
  }

  Future<void> _seriesMenu(ShelfSeries series, Offset position) async {
    if (_changing || !widget.canMutate()) return;
    final choice = await showMenu<String>(
      context: context,
      position: _menuPosition(position),
      items: const [
        PopupMenuItem(value: 'rename', child: Text('重命名系列')),
        PopupMenuItem(value: 'remove', child: Text('解散系列（保留书籍）')),
      ],
    );
    if (!mounted || choice == null) return;
    if (choice == 'rename') {
      final name = await _namePrompt('系列名称', initial: series.name);
      if (!mounted || name == null) return;
      await _change(
        () => _saveLayout(
          _layout.copyWith(
            series: [
              for (final entry in _layout.series)
                entry.id == series.id ? entry.copyWith(name: name) : entry,
            ],
          ),
          canCommit: _canContinue,
        ),
      );
    } else {
      await _change(
        () => _saveLayout(
          _layout.copyWith(
            series: _layout.series.where((s) => s.id != series.id).toList(),
            books: {
              for (final entry in _layout.books.entries)
                entry.key: entry.value.seriesId == series.id
                    ? entry.value.copyWith(clearSeries: true)
                    : entry.value,
            },
          ),
          canCommit: _canContinue,
        ),
      );
    }
  }

  Future<void> _spine(ShelfBook item) => _change(() async {
    final name = await chooseSpineImage(
      _layouts,
      context: context,
      canMutate: _canContinue,
    );
    if (name == null) return;
    _checkContinue();
    final key = _identities[item.book.id];
    if (key == null) throw const FormatException('书籍身份已变化');
    await _saveLayout(
      _layout.copyWith(
        books: {
          ..._layout.books,
          key: _placement(item).copyWith(spineCover: name),
        },
      ),
      canCommit: _canContinue,
    );
  });

  Future<void> _emptyTrash() async {
    if (!widget.canMutate()) return;
    final all = await widget.repository.page(trash: true);
    if (!mounted || all.total == 0) return;
    if (!await _confirm(
      '清空回收站？',
      '将永久删除回收站中的 ${all.total} 本书及其全部阅读、解释、点子和讨论记录。已有外部备份不会删除。',
      '永久清空',
    )) {
      return;
    }
    await _change(() async {
      while (true) {
        final page = await widget.repository.page(trash: true);
        if (page.books.isEmpty) break;
        for (final book in page.books) {
          await widget.repository.purge(book.book.id);
        }
      }
    });
  }

  Future<void> _manageGroups() async {
    if (!widget.canMutate()) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ShelfGroupsPage(
          repository: widget.repository,
          canMutate: widget.canMutate,
          canContinueMutating: widget.canContinueMutating,
          onBusy: widget.onBusy,
        ),
      ),
    );
    if (mounted) await refresh(reset: true);
  }

  Future<void> _reorder(int from, int target, {bool after = false}) =>
      _order != ShelfOrder.manual || _selecting
      ? Future<void>.value()
      : _change(() => widget.repository.move(from, target, after: after));

  void _toggle(int id) {
    if (_changing) return;
    if (!_selected.contains(id) && _selected.length >= 10000) {
      setState(() => _error = '一次最多选择10000本书，请分批整理');
      return;
    }
    setState(() {
      if (!_selected.add(id)) _selected.remove(id);
    });
  }

  void _selectPage() {
    final ids = _data.books.map((b) => b.book.id).toSet();
    if ({..._selected, ...ids}.length > 10000) {
      setState(() => _error = '一次最多选择10000本书，请分批整理');
      return;
    }
    setState(() => _selected.addAll(ids));
  }

  Future<void> _batch() async {
    if (_selected.isEmpty || _changing || !widget.canMutate()) return;
    final choice = await showDialog<_BatchEdit>(
      context: context,
      builder: (_) => _BatchEditDialog(count: _selected.length),
    );
    if (choice == null || !mounted) return;
    final ids = _selected.toList(growable: false);
    await _change(() async {
      _checkContinue();
      await widget.repository.batchEdit(
        ids,
        group: choice.group,
        addTags: choice.tags,
        canCommit: _canContinue,
      );
      if (mounted) {
        setState(() {
          _selected.clear();
          _selecting = false;
        });
      }
    });
  }

  @override
  void dispose() {
    _query.dispose();
    _tag.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Widget _cover(ShelfBook item, {bool compact = false}) {
    Widget bound([Widget? artwork]) => BoundBookCover(
      id: item.book.id,
      title: item.book.title,
      author: item.author,
      artwork: artwork,
    );
    if (item.cover.isEmpty) return bound();
    return Image.file(
      File(p.join(widget.repository.root.path, 'covers', item.cover)),
      fit: BoxFit.cover,
      cacheWidth: compact ? 128 : 320,
      frameBuilder: (context, image, frame, synchronous) =>
          bound(synchronous || frame != null ? image : null),
      errorBuilder: (_, _, _) => bound(),
    );
  }

  Widget _book(ShelfBook item) {
    final face = InkWell(
      onTap: _changing || widget.trash || item.book.state != 'ready'
          ? null
          : () => _selecting ? _toggle(item.book.id) : _showBookDetails(item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: InkWell(
              key: ValueKey('shelf-open-${item.book.id}'),
              onTap: _changing || widget.trash || item.book.state != 'ready'
                  ? null
                  : () => _selecting
                        ? _toggle(item.book.id)
                        : _showBookDetails(item),
              child: _cover(item),
            ),
          ),
          SizedBox(
            height: MediaQuery.textScalerOf(context).scale(16) * 2 + 28,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        item.book.title,
                        style: Theme.of(context).textTheme.titleSmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        item.book.state == 'ready'
                            ? (item.author.isNotEmpty
                                  ? item.author
                                  : '${_typeLabel(item.contentType)}${item.group.isEmpty ? '' : ' · ${item.group}'}')
                            : switch (item.book.state) {
                                'failed' => '导入失败',
                                'cancelled' => '已暂停',
                                _ => '尚未完成',
                              },
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (_selecting)
                  Checkbox(
                    key: ValueKey('shelf-select-${item.book.id}'),
                    value: _selected.contains(item.book.id),
                    onChanged: _changing ? null : (_) => _toggle(item.book.id),
                  )
                else
                  PopupMenuButton<String>(
                    tooltip: '管理《${item.book.title}》',
                    enabled: !_changing,
                    onSelected: (v) => _action(v, item),
                    itemBuilder: (_) => widget.trash
                        ? [
                            const PopupMenuItem(
                              value: 'restore',
                              child: Text('恢复到书架'),
                            ),
                            const PopupMenuItem(
                              value: 'purge',
                              child: Text('永久删除'),
                            ),
                          ]
                        : [
                            const PopupMenuItem(
                              value: 'edit',
                              child: Text('书名 / 分组 / 标签'),
                            ),
                            const PopupMenuItem(
                              value: 'cover',
                              child: Text('上传封面'),
                            ),
                            const PopupMenuItem(
                              value: 'trash',
                              child: Text('移入回收站'),
                            ),
                          ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    final card = GestureDetector(
      onSecondaryTapDown: (details) => _bookMenu(item, details.globalPosition),
      child: face,
    );
    if (widget.trash || _selecting || _order != ShelfOrder.manual) return card;
    return DragTarget<int>(
      onWillAcceptWithDetails: (d) => d.data != item.book.id && !_changing,
      onAcceptWithDetails: (d) => _reorder(d.data, item.book.id),
      builder: (context, candidates, rejected) => DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(
            color: candidates.isEmpty
                ? Colors.transparent
                : Theme.of(context).colorScheme.primary,
            width: 2,
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: LongPressDraggable<int>(
          data: item.book.id,
          maxSimultaneousDrags: _changing ? 0 : 1,
          feedback: Material(
            elevation: 8,
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(width: 110, height: 155, child: _cover(item)),
          ),
          childWhenDragging: Opacity(opacity: .35, child: card),
          child: card,
        ),
      ),
    );
  }

  Widget _listBook(ShelfBook item) => GestureDetector(
    onSecondaryTapDown: (details) => _bookMenu(item, details.globalPosition),
    child: Padding(
      padding: const EdgeInsets.only(bottom: 1),
      child: Material(
        color: _selected.contains(item.book.id)
            ? Theme.of(context).colorScheme.primaryContainer
            : Theme.of(context).colorScheme.surface,
        shape: Border(
          bottom: BorderSide(color: Theme.of(context).dividerColor),
        ),
        child: InkWell(
          key: ValueKey('shelf-open-${item.book.id}'),
          onTap: _changing || widget.trash || item.book.state != 'ready'
              ? null
              : () =>
                    _selecting ? _toggle(item.book.id) : _showBookDetails(item),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                SizedBox(
                  width: 54,
                  height: 81,
                  child: _cover(item, compact: true),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.book.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      if (item.author.isNotEmpty)
                        Text(
                          item.author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      Text(
                        '${_typeLabel(item.contentType)}${item.group.isEmpty ? '' : ' · ${item.group}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (_selecting)
                  Checkbox(
                    key: ValueKey('shelf-select-${item.book.id}'),
                    value: _selected.contains(item.book.id),
                    onChanged: _changing ? null : (_) => _toggle(item.book.id),
                  )
                else
                  PopupMenuButton<String>(
                    tooltip: '管理《${item.book.title}》',
                    enabled: !_changing,
                    onSelected: (value) => _action(value, item),
                    itemBuilder: (_) => widget.trash
                        ? [
                            const PopupMenuItem(
                              value: 'restore',
                              child: Text('恢复到书架'),
                            ),
                            const PopupMenuItem(
                              value: 'purge',
                              child: Text('永久删除'),
                            ),
                          ]
                        : [
                            const PopupMenuItem(
                              value: 'edit',
                              child: Text('书名 / 分组 / 标签'),
                            ),
                            const PopupMenuItem(
                              value: 'cover',
                              child: Text('上传封面'),
                            ),
                            const PopupMenuItem(
                              value: 'trash',
                              child: Text('移入回收站'),
                            ),
                          ],
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _viewPicker() {
    final active = _physical
        ? 'cabinet'
        : _list
        ? 'list'
        : 'cover';
    final colors = Theme.of(context).colorScheme;
    final alternateView = switch ((active, widget.trash)) {
      ('cabinet', _) || ('list', true) => 'cover',
      (_, true) => 'list',
      _ => 'cabinet',
    };
    final views = [
      if (!widget.trash) ('cabinet', '拟真书架', Icons.shelves),
      ('cover', '封面平铺', Icons.grid_view_outlined),
      ('list', '列表', Icons.view_list_outlined),
    ];
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(7),
      ),
      padding: const EdgeInsets.all(2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (mode, label, icon) in views)
            IconButton(
              key: mode == alternateView
                  ? const ValueKey('shelf-view-toggle')
                  : ValueKey('shelf-view-$mode'),
              tooltip: label,
              isSelected: active == mode,
              style: IconButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
                backgroundColor: active == mode
                    ? colors.secondaryContainer
                    : Colors.transparent,
                foregroundColor: active == mode
                    ? colors.onSecondaryContainer
                    : colors.onSurfaceVariant,
                minimumSize: const Size(36, 34),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: Icon(icon, size: 18),
              onPressed: _changing || !_preferencesReady
                  ? null
                  : () {
                      setState(() {
                        _realistic = mode == 'cabinet';
                        _list = mode == 'list';
                        if (_realistic) {
                          _selecting = false;
                          _selected.clear();
                        }
                      });
                      _savePreferences();
                    },
            ),
        ],
      ),
    );
  }

  String _typeLabel(String type) => switch (type) {
    'comic' => '漫画',
    'report' => '报告',
    _ => '小说',
  };

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_changing,
    child: GestureDetector(
      onSecondaryTapDown: widget.trash || _physical
          ? null
          : (details) =>
                _shelfMenu(_layout.levels.first.id, details.globalPosition),
      child: CustomScrollView(
        key: const ValueKey('shelf-scroll'),
        controller: _scroll,
        scrollCacheExtent: const ScrollCacheExtent.pixels(0),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 14),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LayoutBuilder(
                    builder: (context, box) {
                      final colors = Theme.of(context).colorScheme;
                      final heading = Wrap(
                        spacing: 14,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Semantics(
                            header: true,
                            child: Text(
                              widget.trash ? '回收站' : '我的书架',
                              style: Theme.of(context).textTheme.headlineMedium
                                  ?.copyWith(
                                    fontFamily: 'SimSun',
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 1.2,
                                  ),
                            ),
                          ),
                          if (_preferencesReady && !_loading)
                            Text(
                              '共 ${_data.total} 本',
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: colors.onSurfaceVariant),
                            ),
                        ],
                      );
                      final search = TextField(
                        key: const ValueKey('shelf-search'),
                        controller: _query,
                        maxLength: 200,
                        decoration: InputDecoration(
                          hintText: '查找书名或作者',
                          counterText: '',
                          isDense: true,
                          suffixIcon: IconButton(
                            tooltip: '查找书籍',
                            onPressed: () => refresh(reset: true),
                            icon: const Icon(Icons.search, size: 20),
                          ),
                        ),
                        onSubmitted: (_) => refresh(reset: true),
                      );
                      final actions = widget.headerActions;
                      final largeText =
                          MediaQuery.textScalerOf(context).scale(16) > 22;
                      if (!largeText &&
                          box.maxWidth >= (actions == null ? 600 : 900)) {
                        return Row(
                          children: [
                            Expanded(child: heading),
                            const SizedBox(width: 16),
                            SizedBox(
                              width: actions == null ? 290 : 225,
                              child: search,
                            ),
                            if (actions != null) ...[
                              const SizedBox(width: 16),
                              actions,
                            ],
                          ],
                        );
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (actions == null)
                            heading
                          else
                            Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 12,
                              runSpacing: 8,
                              children: [heading, actions],
                            ),
                          const SizedBox(height: 12),
                          search,
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 16),
                  const Divider(height: 1),
                  const SizedBox(height: 8),
                  DropdownButtonHideUnderline(
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 5,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        SizedBox(
                          width: 135,
                          child: DropdownButton<String>(
                            key: const ValueKey('shelf-group'),
                            isExpanded: true,
                            value: _group == null
                                ? 'all'
                                : _group!.isEmpty
                                ? 'none'
                                : 'group:$_group',
                            menuMaxHeight: 350,
                            items: [
                              const DropdownMenuItem(
                                value: 'all',
                                child: Text('全部分组'),
                              ),
                              const DropdownMenuItem(
                                value: 'none',
                                child: Text('未分组'),
                              ),
                              for (final name in _groups)
                                DropdownMenuItem(
                                  value: 'group:$name',
                                  child: Text(
                                    name,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                            onChanged: (v) {
                              _group = v == 'all'
                                  ? null
                                  : v == 'none'
                                  ? ''
                                  : v!.substring(6);
                              refresh(reset: true);
                            },
                          ),
                        ),
                        SizedBox(
                          width: 108,
                          child: DropdownButton<String>(
                            key: const ValueKey('shelf-type'),
                            isExpanded: true,
                            value: _contentType ?? 'all',
                            items: const [
                              DropdownMenuItem(
                                value: 'all',
                                child: Text('全部分类'),
                              ),
                              DropdownMenuItem(
                                value: 'novel',
                                child: Text('小说'),
                              ),
                              DropdownMenuItem(
                                value: 'comic',
                                child: Text('漫画'),
                              ),
                              DropdownMenuItem(
                                value: 'report',
                                child: Text('报告'),
                              ),
                            ],
                            onChanged:
                                _loading || _changing || !_preferencesReady
                                ? null
                                : (value) {
                                    setState(
                                      () => _contentType = value == 'all'
                                          ? null
                                          : value,
                                    );
                                    _savePreferences();
                                    refresh(reset: true);
                                  },
                          ),
                        ),
                        if (!_physical)
                          SizedBox(
                            width: 108,
                            child: DropdownButton<ShelfOrder>(
                              key: const ValueKey('shelf-order'),
                              isExpanded: true,
                              value: _order,
                              items: const [
                                DropdownMenuItem(
                                  value: ShelfOrder.manual,
                                  child: Text('手动排序'),
                                ),
                                DropdownMenuItem(
                                  value: ShelfOrder.title,
                                  child: Text('按书名排序'),
                                ),
                                DropdownMenuItem(
                                  value: ShelfOrder.recent,
                                  child: Text('最近阅读'),
                                ),
                              ],
                              onChanged:
                                  _loading || _changing || !_preferencesReady
                                  ? null
                                  : (value) {
                                      setState(() => _order = value!);
                                      _savePreferences();
                                      refresh(reset: true);
                                    },
                            ),
                          ),
                        SizedBox(
                          width: 120,
                          child: TextField(
                            key: const ValueKey('shelf-tag'),
                            controller: _tag,
                            maxLength: 30,
                            decoration: const InputDecoration(
                              hintText: '精确标签',
                              counterText: '',
                              isDense: true,
                              prefixIcon: Icon(Icons.tag, size: 15),
                              prefixIconConstraints: BoxConstraints(
                                minWidth: 30,
                              ),
                            ),
                            onSubmitted: (_) => refresh(reset: true),
                          ),
                        ),
                        _viewPicker(),
                        if (!widget.trash)
                          PopupMenuButton<String>(
                            enabled: !_changing,
                            tooltip: '书架管理',
                            onSelected: (value) {
                              if (value == 'groups') _manageGroups();
                              if (value == 'level') _addShelf();
                            },
                            itemBuilder: (_) => [
                              const PopupMenuItem(
                                value: 'groups',
                                child: Text('管理分组'),
                              ),
                              if (_physical)
                                PopupMenuItem(
                                  value: 'level',
                                  enabled: _layoutReady,
                                  child: const Text('新增书架层'),
                                ),
                            ],
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 8,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text('管理'),
                                  Icon(Icons.expand_more, size: 16),
                                ],
                              ),
                            ),
                          ),
                        if (widget.trash)
                          TextButton(
                            onPressed: _changing || _data.total == 0
                                ? null
                                : _emptyTrash,
                            child: const Text('手动清空回收站'),
                          ),
                        if (!widget.trash)
                          TextButton(
                            key: const ValueKey('shelf-batch-mode'),
                            onPressed: _changing
                                ? null
                                : () {
                                    if (!_selecting && !widget.canMutate()) {
                                      return;
                                    }
                                    setState(() {
                                      _selecting = !_selecting;
                                      if (!_selecting) _selected.clear();
                                    });
                                  },
                            child: Text(_selecting ? '结束多选' : '批量选择'),
                          ),
                      ],
                    ),
                  ),
                  if (_selecting)
                    Wrap(
                      spacing: 10,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text('已选 ${_selected.length} 本（跨页保留）'),
                        TextButton(
                          onPressed: _changing ? null : _selectPage,
                          child: const Text('选择本页'),
                        ),
                        TextButton(
                          onPressed: _changing || _selected.isEmpty
                              ? null
                              : () => setState(_selected.clear),
                          child: const Text('清除选择'),
                        ),
                        FilledButton(
                          key: const ValueKey('shelf-batch-apply'),
                          onPressed: _changing || _selected.isEmpty
                              ? null
                              : _batch,
                          child: const Text('批量分组 / 标签'),
                        ),
                      ],
                    ),
                  if (_error != null)
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  if (_loading || _changing) const LinearProgressIndicator(),
                  if (_data.books.isEmpty && !_loading)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 25),
                      child: Text(
                        _query.text.isNotEmpty ||
                                _tag.text.isNotEmpty ||
                                _group != null ||
                                _contentType != null
                            ? '没有找到符合条件的书。'
                            : widget.trash
                            ? '回收站是空的'
                            : '书架上还没有书。把文件拖到这里，或点击「导入书籍」。',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            sliver: SliverLayoutBuilder(
              builder: (context, constraints) => _physical
                  ? SliverToBoxAdapter(
                      child: PhysicalBookshelf(
                        poseCycleKey: shelfPoseCycleKey(_shortcutSettings),
                        books: _data.books,
                        identities: _identities,
                        layout: _layout,
                        root: widget.repository.root,
                        enabled: !_changing && !_loading && _layoutReady,
                        scrollController: _scroll,
                        onOpen: _showBookDetails,
                        onBookMenu: _bookMenu,
                        onShelfMenu: _shelfMenu,
                        onRenameShelf: _renameShelf,
                        onSeriesMenu: _seriesMenu,
                        onMove: _movePhysical,
                        onMoveSeries: _moveSeries,
                      ),
                    )
                  : _list
                  ? SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, index) => _listBook(_data.books[index]),
                        childCount: _data.books.length,
                      ),
                    )
                  : SliverGrid(
                      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 182,
                        mainAxisSpacing: 18,
                        crossAxisSpacing: 18,
                        mainAxisExtent:
                            204 +
                            MediaQuery.textScalerOf(context).scale(16) * 2 +
                            28,
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (context, i) => _book(_data.books[i]),
                        childCount: _data.books.length,
                      ),
                    ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                children: [
                  if (!widget.trash &&
                      !_physical &&
                      !_list &&
                      !_selecting &&
                      _order == ShelfOrder.manual &&
                      _data.books.isNotEmpty)
                    DragTarget<int>(
                      onAcceptWithDetails: (d) => _reorder(
                        d.data,
                        _data.books.last.book.id,
                        after: true,
                      ),
                      builder: (context, candidates, rejected) => Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: candidates.isEmpty
                                ? WindowAppearance.of(context)
                                      .background(Colors.grey)
                                : Theme.of(context).colorScheme.primary,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Text('拖到这里，放在本页末尾'),
                      ),
                    ),
                  if (_data.total > 24) const SizedBox(height: 12),
                  if (_data.total > 24)
                    Wrap(
                      spacing: 16,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        TextButton(
                          onPressed: _page == 0 || _loading
                              ? null
                              : () {
                                  _page--;
                                  refresh();
                                  _scroll.jumpTo(0);
                                },
                          child: const Text('上一页'),
                        ),
                        Text(
                          '${_page + 1} / ${(_data.total == 0 ? 1 : (_data.total + 23) ~/ 24)}',
                        ),
                        TextButton(
                          onPressed: (_page + 1) * 24 >= _data.total || _loading
                              ? null
                              : () {
                                  _page++;
                                  refresh();
                                  _scroll.jumpTo(0);
                                },
                          child: const Text('下一页'),
                        ),
                      ],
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

class _ShelfNamePrompt extends StatefulWidget {
  const _ShelfNamePrompt({required this.title, required this.initial});
  final String title, initial;
  @override
  State<_ShelfNamePrompt> createState() => _ShelfNamePromptState();
}

class _ShelfNamePromptState extends State<_ShelfNamePrompt> {
  late final _name = TextEditingController(text: widget.initial);
  String? _error;
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _name.text.trim();
    if (value.isEmpty ||
        value.length > 60 ||
        value.contains(RegExp(r'[\x00-\x1f]'))) {
      setState(() => _error = '名称为1至60个字符，不能包含换行');
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _name,
      autofocus: true,
      maxLength: 60,
      decoration: InputDecoration(labelText: '名称', errorText: _error),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}

class _BatchEdit {
  const _BatchEdit(this.group, this.tags);
  final String? group;
  final List<String> tags;
}

class _BatchEditDialog extends StatefulWidget {
  const _BatchEditDialog({required this.count});
  final int count;
  @override
  State<_BatchEditDialog> createState() => _BatchEditDialogState();
}

class _BatchEditDialogState extends State<_BatchEditDialog> {
  final _group = TextEditingController(), _tags = TextEditingController();
  bool _move = false;
  String? _error;
  @override
  void dispose() {
    _group.dispose();
    _tags.dispose();
    super.dispose();
  }

  void _apply() {
    try {
      final tags = ShelfRepository.parseTags(_tags.text);
      if (!_move && tags.isEmpty) {
        throw const FormatException('请选择移动分组，或填写要添加的标签');
      }
      Navigator.pop(
        context,
        _BatchEdit(_move ? _group.text.trim() : null, tags),
      );
    } catch (error) {
      setState(
        () => _error = error is FormatException
            ? error.message
            : '最多12个标签，每个不超过30字符',
      );
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('整理所选 ${widget.count} 本书'),
    scrollable: true,
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CheckboxListTile(
            key: const ValueKey('shelf-batch-group-enabled'),
            contentPadding: EdgeInsets.zero,
            title: const Text('移动到分组'),
            value: _move,
            onChanged: (value) => setState(() => _move = value!),
          ),
          TextField(
            key: const ValueKey('shelf-batch-group'),
            controller: _group,
            enabled: _move,
            maxLength: 30,
            decoration: const InputDecoration(labelText: '目标分组（留空为未分组）'),
          ),
          TextField(
            key: const ValueKey('shelf-batch-tags'),
            controller: _tags,
            maxLength: 380,
            decoration: const InputDecoration(labelText: '添加标签，用逗号分隔'),
          ),
          const Text('已有标签会保留；只修改本次选中的书籍。'),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('shelf-batch-confirm'),
        onPressed: _apply,
        child: Text('应用到 ${widget.count} 本'),
      ),
    ],
  );
}

class BookEditPage extends StatefulWidget {
  const BookEditPage({
    super.key,
    required this.repository,
    required this.initial,
    this.canMutate,
    this.canContinueMutating,
    this.onBusy,
    this.onChooseSpine,
  });
  final ShelfRepository repository;
  final ShelfBook initial;
  final bool Function()? canMutate, canContinueMutating;
  final ValueChanged<bool>? onBusy;
  final Future<void> Function()? onChooseSpine;
  @override
  State<BookEditPage> createState() => _BookEditPageState();
}

class _BookEditPageState extends State<BookEditPage> {
  late final _title = TextEditingController(text: widget.initial.book.title),
      _group = TextEditingController(text: widget.initial.group),
      _tags = TextEditingController(text: widget.initial.tags.join('，')),
      _author = TextEditingController(text: widget.initial.author);
  late String _contentType = widget.initial.contentType;
  bool _saving = false;
  String? _error;
  late String _coverName = widget.initial.cover;

  Future<void> _changeImage({bool spine = false}) async {
    if (_saving || widget.canMutate?.call() == false) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    if (!spine) widget.onBusy?.call(true);
    try {
      if (spine) {
        await widget.onChooseSpine?.call();
      } else {
        await chooseBookCover(
          widget.repository,
          widget.initial.book.id,
          context: context,
          canMutate: () =>
              mounted &&
              (widget.canContinueMutating?.call() ??
                  widget.canMutate?.call() ??
                  true),
        );
        final updated = await widget.repository.byId(widget.initial.book.id);
        if (mounted && updated != null) {
          setState(() => _coverName = updated.cover);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () =>
              _error = error is FormatException ? error.message : '图片未保存，请检查文件',
        );
      }
    } finally {
      if (!spine) widget.onBusy?.call(false);
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _group.dispose();
    _tags.dispose();
    _author.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || widget.canMutate?.call() == false) return;
    setState(() => _saving = true);
    widget.onBusy?.call(true);
    try {
      if (!mounted ||
          (widget.canContinueMutating?.call() ??
                  widget.canMutate?.call() ??
                  true) ==
              false) {
        throw const FormatException('书库状态已变化，请结束当前任务后重试');
      }
      await widget.repository.edit(
        widget.initial.book.id,
        title: _title.text,
        group: _group.text,
        tags: ShelfRepository.parseTags(_tags.text),
        author: _author.text,
        contentType: _contentType,
        canCommit: () =>
            mounted &&
            (widget.canContinueMutating?.call() ??
                widget.canMutate?.call() ??
                true),
      );
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = error is FormatException
              ? error.message
              : '保存失败：书名最多200字符且不能为空；作者最多120字符；分组和单个标签最多30字符，标签最多12个。';
        });
      }
    } finally {
      widget.onBusy?.call(false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: Scaffold(
      appBar: AppBar(title: const Text('编辑书籍')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 28, 24, 32),
            children: [
              Row(
                children: [
                  SizedBox(
                    width: 76,
                    height: 110,
                    child: BoundBookCover(
                      id: widget.initial.book.id,
                      title: _title.text,
                      author: _author.text,
                      artwork: _coverName.isEmpty
                          ? null
                          : Image.file(
                              File(
                                p.join(
                                  widget.repository.root.path,
                                  'covers',
                                  _coverName,
                                ),
                              ),
                              fit: BoxFit.cover,
                              cacheWidth: 152,
                              errorBuilder: (_, _, _) => BoundBookCover(
                                id: widget.initial.book.id,
                                title: _title.text,
                                author: _author.text,
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 18),
                  Expanded(
                    child: Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _saving ? null : _changeImage,
                          icon: const Icon(Icons.image_outlined),
                          label: const Text('修改封面'),
                        ),
                        if (widget.onChooseSpine != null)
                          OutlinedButton.icon(
                            onPressed: _saving
                                ? null
                                : () => _changeImage(spine: true),
                            icon: const Icon(Icons.view_week_outlined),
                            label: const Text('修改书脊封面'),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 22),
              const Divider(height: 1),
              const SizedBox(height: 20),
              TextField(
                key: const ValueKey('book-title'),
                controller: _title,
                maxLength: 200,
                decoration: const InputDecoration(labelText: '书名'),
              ),
              TextField(
                key: const ValueKey('book-author'),
                controller: _author,
                maxLength: 120,
                decoration: const InputDecoration(labelText: '作者（可留空）'),
              ),
              DropdownButtonFormField<String>(
                key: const ValueKey('book-content-type'),
                initialValue: _contentType,
                decoration: const InputDecoration(labelText: '内容分类'),
                items: const [
                  DropdownMenuItem(value: 'novel', child: Text('小说')),
                  DropdownMenuItem(value: 'comic', child: Text('漫画')),
                  DropdownMenuItem(value: 'report', child: Text('报告')),
                ],
                onChanged: _saving
                    ? null
                    : (value) => setState(() => _contentType = value!),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('book-group'),
                controller: _group,
                maxLength: 30,
                decoration: const InputDecoration(
                  labelText: '分组',
                  hintText: '未分组',
                ),
              ),
              TextField(
                key: const ValueKey('book-tags'),
                controller: _tags,
                maxLength: 380,
                decoration: const InputDecoration(
                  labelText: '标签',
                  hintText: '多个标签用逗号分隔',
                ),
              ),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: _saving ? null : _save,
                  child: const Text('保存书籍信息'),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class ShelfGroupsPage extends StatefulWidget {
  const ShelfGroupsPage({
    super.key,
    required this.repository,
    this.canMutate,
    this.canContinueMutating,
    this.onBusy,
  });
  final ShelfRepository repository;
  final bool Function()? canMutate, canContinueMutating;
  final ValueChanged<bool>? onBusy;
  @override
  State<ShelfGroupsPage> createState() => _ShelfGroupsPageState();
}

class _ShelfGroupsPageState extends State<ShelfGroupsPage> {
  List<String> _groups = [];
  String? _error;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await widget.repository.groups();
    if (mounted) setState(() => _groups = list);
  }

  Future<void> _edit({String? previous, bool delete = false}) async {
    if (_busy || widget.canMutate?.call() == false) return;
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _GroupNameDialog(previous: previous, delete: delete),
    );
    if (result == null || !mounted) return;
    if (widget.canMutate?.call() == false) return;
    setState(() => _busy = true);
    widget.onBusy?.call(true);
    try {
      if ((widget.canContinueMutating?.call() ??
              widget.canMutate?.call() ??
              true) ==
          false) {
        throw const FormatException('书库状态已变化，请结束当前任务后重试');
      }
      if (delete) {
        await widget.repository.deleteGroup(previous!);
      } else {
        await widget.repository.saveGroup(result, previous: previous);
      }
      await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '分组名称为1至30字符，最多500个分组');
    } finally {
      widget.onBusy?.call(false);
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reorder(int oldIndex, int newIndex) async {
    if (_busy || widget.canMutate?.call() == false) return;
    final ordered = List<String>.of(_groups);
    ordered.insert(newIndex, ordered.removeAt(oldIndex));
    setState(() => _busy = true);
    widget.onBusy?.call(true);
    try {
      if ((widget.canContinueMutating?.call() ??
              widget.canMutate?.call() ??
              true) ==
          false) {
        throw const FormatException('书库状态已变化');
      }
      await widget.repository.reorderGroups(ordered);
      await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '分组排序未完成，请重试');
    } finally {
      widget.onBusy?.call(false);
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(
        title: const Text('管理分组'),
        actions: [
          IconButton(
            tooltip: '新建分组',
            onPressed: _busy ? null : () => _edit(),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error != null) Text(_error!),
              if (_groups.isEmpty && _error == null && !_busy)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('还没有分组。点击右上角的加号创建。'),
                ),
              Expanded(
                child: ReorderableListView.builder(
                  padding: const EdgeInsets.fromLTRB(18, 12, 28, 12),
                  itemCount: _groups.length,
                  onReorderItem: _reorder,
                  itemBuilder: (context, i) => ListTile(
                    key: ValueKey('shelf-group-${_groups[i]}'),
                    title: Text(_groups[i]),
                    onTap: _busy ? null : () => _edit(previous: _groups[i]),
                    trailing: IconButton(
                      tooltip: '删除分组',
                      onPressed: _busy
                          ? null
                          : () => _edit(previous: _groups[i], delete: true),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _GroupNameDialog extends StatefulWidget {
  const _GroupNameDialog({this.previous, required this.delete});
  final String? previous;
  final bool delete;
  @override
  State<_GroupNameDialog> createState() => _GroupNameDialogState();
}

class _GroupNameDialogState extends State<_GroupNameDialog> {
  late final _name = TextEditingController(text: widget.previous ?? '');
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.delete
          ? '删除分组？'
          : widget.previous == null
          ? '新建分组'
          : '重命名分组',
    ),
    content: widget.delete
        ? const Text('组内书籍会移到“未分组”，不会删除书籍。')
        : TextField(
            controller: _name,
            maxLength: 30,
            autofocus: true,
            decoration: const InputDecoration(labelText: '分组名称'),
          ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _name.text),
        child: Text(widget.delete ? '删除分组' : '保存'),
      ),
    ],
  );
}
