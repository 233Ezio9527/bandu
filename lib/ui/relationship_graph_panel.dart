import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../data/reader_store.dart';
import '../graph/relationship_graph.dart';

class RelationshipGraphPanel extends StatefulWidget {
  const RelationshipGraphPanel({
    super.key,
    required this.book,
    required this.create,
  });

  final BookEntry book;
  final RelationshipGraphController Function(BookEntry book) create;

  @override
  State<RelationshipGraphPanel> createState() => _RelationshipGraphPanelState();
}

class _RelationshipGraphPanelState extends State<RelationshipGraphPanel> {
  late final _controller = widget.create(widget.book);
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await _controller.load();
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) {
      final c = _controller;
      final graph = c.graph;
      final empty = graph.nodes.isEmpty;
      final colors = Theme.of(context).colorScheme;
      final counted = graph.nodes
          .where((n) => n.kind == RelationshipKind.character)
          .length;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 16,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                header: true,
                child: Text(
                  '人物与事件',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              if (c.busy && !_loading)
                TextButton.icon(
                  onPressed: c.cancel,
                  icon: const Icon(Icons.stop_circle_outlined, size: 17),
                  label: const Text('停止'),
                )
              else if (!_loading && c.hasPending)
                Tooltip(
                  message: '用本书设置的模型整理新增的已读原文，并保留出处。',
                  child: OutlinedButton.icon(
                    onPressed: c.generate,
                    icon: Icon(
                      empty ? Icons.hub_outlined : Icons.refresh,
                      size: 16,
                    ),
                    label: Text(empty ? '生成关系图' : '更新关系图'),
                  ),
                )
              else if (!_loading && c.message != null)
                TextButton(
                  onPressed: () {
                    setState(() => _loading = true);
                    _load();
                  },
                  child: const Text('重新读取'),
                )
              else if (!_loading && !empty && c.message == null)
                Text(
                  '已更新',
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (!empty)
            Text(
              '$counted 位人物 · ${graph.nodes.length - counted} 件事件',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant),
            ),
          if (_loading || c.busy) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: c.total > 0 && c.busy
                  ? (c.processed / c.total).clamp(0.0, 1.0)
                  : null,
            ),
            const SizedBox(height: 6),
            if (c.busy && !_loading)
              Text(
                c.processed > 0 ? '已处理 ${c.processed} 段' : '正在整理已读内容…',
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
          if (!_loading && !c.busy && (c.message?.isNotEmpty ?? false))
            Semantics(
              liveRegion: true,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(c.message!),
              ),
            )
          else if (!_loading && !c.busy && empty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Text(
                !c.hasReadContent
                    ? widget.book.kind == 'pdf'
                          ? '这本 PDF 暂无可分析的已读文字。图谱需要可提取的文字层和阅读记录。'
                          : '读过一段之后，可以在这里生成人物和事件关系图。'
                    : c.hasPending
                    ? '用本书设置的模型整理已读原文，并保留出处。'
                    : '已读内容中暂未找到可确认的人物或事件。',
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
            ),
          if (!empty) ...[
            if (graph.edges.any((e) => e.triggerId != null))
              Text(
                '箭头表示关联方向，虚线连接触发事件。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            const SizedBox(height: 12),
            _GraphView(graph: graph),
          ],
        ],
      );
    },
  );
}

String _nodeType(RelationshipNode node) => node.isProtagonist
    ? '主角'
    : node.kind == RelationshipKind.event
    ? '事件'
    : '人物';

IconData _nodeIcon(RelationshipNode node) => node.isProtagonist
    ? Icons.person
    : node.kind == RelationshipKind.event
    ? Icons.flag_outlined
    : Icons.person_outline;

// Only verified relationships and quotes contribute to the initial viewpoint.
// A connected character can anchor an early graph before a protagonist is known.
RelationshipNode _narrativeCenter(RelationshipGraph graph) {
  final neighbors = <String, Set<String>>{};
  for (final edge in graph.edges) {
    (neighbors[edge.from] ??= {}).add(edge.to);
    (neighbors[edge.to] ??= {}).add(edge.from);
  }
  final leads = graph.nodes.where((n) => n.isProtagonist);
  final people = graph.nodes.where((n) => n.kind == RelationshipKind.character);
  final candidates = leads.isNotEmpty
      ? leads
      : people.isNotEmpty
      ? people
      : graph.nodes;
  return candidates.reduce((best, next) {
    final degree = (neighbors[next.id]?.length ?? 0).compareTo(
      neighbors[best.id]?.length ?? 0,
    );
    if (degree != 0) return degree > 0 ? next : best;
    return next.sources.length > best.sources.length ? next : best;
  });
}

class _GraphView extends StatefulWidget {
  const _GraphView({required this.graph});
  final RelationshipGraph graph;

  @override
  State<_GraphView> createState() => _GraphViewState();
}

class _GraphViewState extends State<_GraphView> {
  String? _centerId, _selectedId;
  int _page = 0;

  void _center(RelationshipNode node) => setState(() {
    _centerId = node.id;
    _selectedId = node.id;
    _page = 0;
  });

  @override
  Widget build(BuildContext context) {
    final graph = widget.graph;
    final byId = {for (final n in graph.nodes) n.id: n};
    final lead = _narrativeCenter(graph);
    final focus = byId[_centerId] ?? lead;
    final neighbors = <String>{
      for (final e in graph.edges) ...[
        if (e.from == focus.id) e.to,
        if (e.to == focus.id) e.from,
        if ((e.from == focus.id || e.to == focus.id) && e.triggerId != null)
          e.triggerId!,
        if (e.triggerId == focus.id) ...[e.from, e.to],
      ],
    };
    final others = [
      ...graph.nodes.where((n) => n.id != focus.id && neighbors.contains(n.id)),
      ...graph.nodes.where(
        (n) => n.id != focus.id && !neighbors.contains(n.id),
      ),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final small =
            box.maxWidth < 440 ||
            MediaQuery.textScalerOf(context).scale(13) > 20;
        final perPage = small ? 4 : 6;
        final pages = math.max(1, (others.length / perPage).ceil());
        final page = _page.clamp(0, pages - 1);
        final visible = [focus, ...others.skip(page * perPage).take(perPage)];
        final selected =
            visible.where((n) => n.id == _selectedId).firstOrNull ?? focus;
        final linked = graph.edges
            .where(
              (e) =>
                  e.from == selected.id ||
                  e.to == selected.id ||
                  e.triggerId == selected.id,
            )
            .toList();
        final colors = Theme.of(context).colorScheme;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!lead.isProtagonist)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  lead.kind == RelationshipKind.character
                      ? '暂定中心 · ${lead.name}（主角待确认）'
                      : '已读内容尚未确认人物。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                border: Border.all(color: colors.outlineVariant),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Column(
                  children: [
                    SizedBox(
                      width: double.infinity,
                      height: small ? 220 : 245,
                      child: _NodeMap(
                        nodes: visible,
                        links: graph.edges,
                        selected: selected.id,
                        onSelect: (n) => setState(() => _selectedId = n.id),
                        small: small,
                      ),
                    ),
                    Wrap(
                      spacing: 4,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      alignment: WrapAlignment.center,
                      children: [
                        TextButton.icon(
                          onPressed: () async {
                            final chosen = await showDialog<RelationshipNode>(
                              context: context,
                              builder: (_) => _FindNode(nodes: graph.nodes),
                            );
                            if (mounted && chosen != null) _center(chosen);
                          },
                          icon: const Icon(Icons.search, size: 16),
                          label: const Text('找人物或事件'),
                        ),
                        if (focus.id != lead.id)
                          TextButton(
                            onPressed: () => _center(lead),
                            child: Text(lead.isProtagonist ? '回到主角' : '回到初始中心'),
                          ),
                        if (pages > 1) ...[
                          IconButton(
                            tooltip: '上一组',
                            icon: const Icon(Icons.chevron_left),
                            onPressed: page <= 0
                                ? null
                                : () => setState(() {
                                    _page = page - 1;
                                    _selectedId = null;
                                  }),
                          ),
                          Text(
                            '${page + 1} / $pages',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          IconButton(
                            tooltip: '下一组',
                            icon: const Icon(Icons.chevron_right),
                            onPressed: page + 1 >= pages
                                ? null
                                : () => setState(() {
                                    _page = page + 1;
                                    _selectedId = null;
                                  }),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 3,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  selected.name,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                Text(
                  _nodeType(selected),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (selected.id != focus.id)
                  TextButton(
                    onPressed: () => _center(selected),
                    child: const Text('以此为中心'),
                  ),
              ],
            ),
            if (selected.kind == RelationshipKind.character &&
                selected.aliases.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '别称 · ${selected.aliases.join('、')}',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            for (final edge in linked.take(2))
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _edgeTitle(edge, byId),
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                TextButton.icon(
                  onPressed: linked.isEmpty
                      ? null
                      : () async {
                          final next = await _showRelations(
                            context,
                            selected,
                            linked,
                            byId,
                          );
                          if (mounted && next != null) _center(next);
                        },
                  icon: const Icon(Icons.account_tree_outlined, size: 16),
                  label: Text('关联（${linked.length}）'),
                ),
                TextButton.icon(
                  onPressed: selected.sources.isEmpty
                      ? null
                      : () => _showSources(
                          context,
                          selected.name,
                          selected.sources,
                        ),
                  icon: const Icon(Icons.format_quote, size: 17),
                  label: Text('原文（${selected.sources.length}）'),
                ),
              ],
            ),
            if (selected.sources.isNotEmpty)
              Container(
                padding: const EdgeInsets.fromLTRB(12, 4, 0, 4),
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(width: 2, color: colors.outlineVariant),
                  ),
                ),
                child: Text(
                  selected.sources.first.text,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _NodeMap extends StatelessWidget {
  const _NodeMap({
    required this.nodes,
    required this.links,
    required this.selected,
    required this.onSelect,
    required this.small,
  });
  final List<RelationshipNode> nodes;
  final List<RelationshipEdge> links;
  final String selected;
  final ValueChanged<RelationshipNode> onSelect;
  final bool small;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final colors = Theme.of(context).colorScheme;
      final w = box.maxWidth, h = box.maxHeight;
      final nodeWidth = math.min(
        small ? 120.0 : 136.0,
        small ? w * .44 : w * .276,
      );
      final nodeHeight = math.min(
        h * .27,
        math.max(40.0, MediaQuery.textScalerOf(context).scale(14) * 1.7 + 12),
      );
      final left = nodeWidth / 2 + 4, right = w - left;
      final top = nodeHeight / 2 + 6, bottom = h - top;
      final slots = <Offset>[
        Offset(w / 2, h / 2),
        if (nodes.length == 2)
          Offset(right, top)
        else ...[
          Offset(left, top),
          Offset(right, bottom),
          Offset(right, top),
          Offset(left, bottom),
          if (!small) ...[Offset(left, h / 2), Offset(right, h / 2)],
        ],
      ];
      final centers = {
        for (var i = 0; i < nodes.length; i++) nodes[i].id: slots[i],
      };
      final visibleLinks = links
          .where(
            (e) => centers.containsKey(e.from) && centers.containsKey(e.to),
          )
          .toList();
      return Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(
                painter: _Edges(
                  centers: centers,
                  nodeSize: Size(nodeWidth, nodeHeight),
                  surface: colors.surfaceContainerLow,
                  textColor: colors.onSurface,
                  scaler: MediaQuery.textScalerOf(context),
                  edges: visibleLinks,
                  selected: selected,
                  normal: colors.outlineVariant,
                  highlight: colors.primary,
                ),
              ),
            ),
          ),
          for (var index = 0; index < nodes.length; index++)
            Positioned.fromRect(
              rect: Rect.fromCenter(
                center: slots[index],
                width: nodeWidth,
                height: nodeHeight,
              ),
              child: _node(context, nodes[index]),
            ),
        ],
      );
    },
  );

  Widget _node(BuildContext context, RelationshipNode node) {
    final colors = Theme.of(context).colorScheme;
    final featured = node.isProtagonist,
        event = node.kind == RelationshipKind.event;
    final selectedNode = selected == node.id;
    final eventTint = Color.alphaBlend(
      colors.tertiary.withValues(alpha: .1),
      colors.surface,
    );
    final fill = featured
        ? colors.primary
        : event
        ? eventTint
        : colors.surface;
    final foreground = featured
        ? colors.onPrimary
        : event
        ? colors.tertiary
        : colors.onSurface;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(event ? 5 : 24),
      side: BorderSide(
        color: selectedNode ? colors.primary : colors.outlineVariant,
        width: selectedNode ? 2 : 1,
      ),
    );
    return Semantics(
      button: true,
      selected: selectedNode,
      label: '${_nodeType(node)}，${node.name}',
      child: Tooltip(
        message: '${_nodeType(node)} · ${node.name}',
        excludeFromSemantics: true,
        child: Material(
          color: fill,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: shape,
            onTap: () => onSelect(node),
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(_nodeIcon(node), size: 15, color: foreground),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        node.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: foreground,
                          fontWeight: selectedNode
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Edges extends CustomPainter {
  const _Edges({
    required this.centers,
    required this.nodeSize,
    required this.edges,
    required this.selected,
    required this.normal,
    required this.highlight,
    required this.surface,
    required this.textColor,
    required this.scaler,
  });
  final Map<String, Offset> centers;
  final Size nodeSize;
  final List<RelationshipEdge> edges;
  final String selected;
  final Color normal, highlight, surface, textColor;
  final TextScaler scaler;

  @override
  void paint(Canvas canvas, Size size) {
    final occupied = [
      for (final pt in centers.values)
        Rect.fromCenter(
          center: pt,
          width: nodeSize.width + 4,
          height: nodeSize.height + 4,
        ),
    ];
    final drawn = <(String, String, String?)>{};
    final labels = <(String, List<Offset>)>[];
    final viewport = Offset.zero & size;

    Offset boundary(Offset source, Offset target) {
      final d = target - source;
      if (d.distance == 0) return source;
      final factor = math.min(
        (nodeSize.width / 2 + 1) / d.dx.abs(),
        (nodeSize.height / 2 + 1) / d.dy.abs(),
      );
      return source + d * factor;
    }

    bool active(RelationshipEdge edge) =>
        edge.from == selected ||
        edge.to == selected ||
        edge.triggerId == selected;
    void draw(RelationshipEdge edge) {
      if (!drawn.add((edge.from, edge.to, edge.triggerId))) return;
      final from = centers[edge.from]!, to = centers[edge.to]!;
      final delta = to - from;
      if (delta.distance == 0) return;
      final bend = Offset(-delta.dy, delta.dx) / delta.distance * 13;
      final control = (from + to) / 2 + bend;
      final start = boundary(from, control), end = boundary(to, control);
      final emphasize = active(edge);
      final pen = Paint()
        ..color = emphasize ? highlight : normal
        ..style = PaintingStyle.stroke
        ..strokeWidth = emphasize ? 1.7 : 1;
      canvas.drawPath(
        Path()
          ..moveTo(start.dx, start.dy)
          ..quadraticBezierTo(control.dx, control.dy, end.dx, end.dy),
        pen,
      );
      final tangent = end - control;
      if (tangent.distance > 1) {
        final unit = tangent / tangent.distance,
            side = Offset(-unit.dy, unit.dx);
        final a = end - unit * 6 + side * 3, b = end - unit * 6 - side * 3;
        canvas.drawPath(
          Path()
            ..moveTo(a.dx, a.dy)
            ..lineTo(end.dx, end.dy)
            ..lineTo(b.dx, b.dy),
          pen,
        );
      }

      Offset at(double t) =>
          start * ((1 - t) * (1 - t)) +
          control * (2 * (1 - t) * t) +
          end * (t * t);
      final mid = at(.5);
      final trigger = centers[edge.triggerId];
      if (trigger != null && trigger != to && trigger != from) {
        final begin = boundary(trigger, mid), diff = mid - begin;
        if (diff.distance > 3) {
          final unit = diff / diff.distance;
          for (double i = 0; i < diff.distance; i += 7) {
            canvas.drawLine(
              begin + unit * i,
              begin + unit * math.min(i + 3, diff.distance),
              pen,
            );
          }
          canvas.drawCircle(mid, 2.5, Paint()..color = pen.color);
        }
      }
      if (emphasize) labels.add((edge.label, [mid, at(.35), at(.65)]));
    }

    for (final edge in edges.where((e) => !active(e))) {
      draw(edge);
    }
    for (final edge in edges.where(active)) {
      draw(edge);
    }

    var count = 0;
    for (final (label, points) in labels) {
      if (count >= 3) break;
      final text = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(
            fontFamily: 'Microsoft YaHei',
            fontSize: 11,
            color: textColor,
          ),
        ),
        textScaler: scaler,
        maxLines: 1,
        ellipsis: '…',
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: 84);
      for (final point in points) {
        final box = Rect.fromCenter(
          center: point,
          width: text.width + 8,
          height: text.height + 3,
        );
        if (!viewport.contains(box.topLeft) ||
            !viewport.contains(box.bottomRight) ||
            occupied.any((r) => r.overlaps(box))) {
          continue;
        }
        occupied.add(box.inflate(3));
        canvas.drawRRect(
          RRect.fromRectAndRadius(box, const Radius.circular(3)),
          Paint()..color = surface,
        );
        text.paint(canvas, Offset(box.left + 4, box.top + 1.5));
        count++;
        break;
      }
      text.dispose();
    }
  }

  @override
  bool shouldRepaint(_Edges old) =>
      old.centers != centers ||
      old.edges != edges ||
      old.nodeSize != nodeSize ||
      old.selected != selected ||
      old.normal != normal ||
      old.highlight != highlight ||
      old.scaler != scaler ||
      old.surface != surface ||
      old.textColor != textColor;
}

String _edgeTitle(RelationshipEdge edge, Map<String, RelationshipNode> nodes) =>
    '${nodes[edge.from]?.name ?? edge.from}　${edge.label} → ${nodes[edge.to]?.name ?? edge.to}';

Future<RelationshipNode?> _showRelations(
  BuildContext context,
  RelationshipNode node,
  List<RelationshipEdge> edges,
  Map<String, RelationshipNode> byId,
) => showDialog<RelationshipNode>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text('${node.name}的关联'),
    content: SizedBox(
      width: 480,
      height: MediaQuery.sizeOf(context).height * .4,
      child: ListView.separated(
        itemCount: edges.length,
        separatorBuilder: (_, _) => const Divider(),
        itemBuilder: (context, index) {
          final edge = edges[index],
              other = byId[edge.from == node.id ? edge.to : edge.from];
          final label =
              '${byId[edge.from]?.name ?? edge.from} → ${byId[edge.to]?.name ?? edge.to}';
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(edge.label, style: Theme.of(context).textTheme.titleSmall),
              Text(label),
              if (byId[edge.triggerId] case final event?)
                TextButton.icon(
                  onPressed: () => Navigator.pop(context, event),
                  icon: const Icon(Icons.flag_outlined, size: 16),
                  label: Text('触发事件 · ${event.name}'),
                ),
              Wrap(
                spacing: 8,
                children: [
                  if (edge.sources.isNotEmpty)
                    TextButton(
                      onPressed: () =>
                          _showSources(context, edge.label, edge.sources),
                      child: const Text('查看原文'),
                    ),
                  if (other != null)
                    TextButton(
                      onPressed: () => Navigator.pop(context, other),
                      child: Text(
                        other.kind == RelationshipKind.event ? '查看事件' : '查看人物',
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  ),
);

Future<void> _showSources(
  BuildContext context,
  String title,
  List<GraphCitation> citations,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text('$title · 原文依据'),
    content: SizedBox(
      width: 480,
      height: MediaQuery.sizeOf(context).height * .4,
      child: ListView.separated(
        itemCount: citations.length,
        separatorBuilder: (_, _) => const Divider(),
        itemBuilder: (context, index) {
          final citation = citations[index];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '原文位置 ${citation.start + 1}–${citation.end}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 6),
              SelectableText(citation.text),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  ),
);

class _FindNode extends StatefulWidget {
  const _FindNode({required this.nodes});
  final List<RelationshipNode> nodes;
  @override
  State<_FindNode> createState() => _FindNodeState();
}

class _FindNodeState extends State<_FindNode> {
  String _query = '';
  @override
  Widget build(BuildContext context) {
    final term = _query.trim().toLowerCase();
    String? matchingAlias(RelationshipNode node) {
      if (term.isEmpty || node.kind != RelationshipKind.character) return null;
      return node.aliases
          .where((name) => name.toLowerCase().contains(term))
          .firstOrNull;
    }

    final matches = widget.nodes
        .where(
          (n) =>
              n.name.toLowerCase().contains(term) || matchingAlias(n) != null,
        )
        .toList();
    return AlertDialog(
      title: const Text('找人物或事件'),
      content: SizedBox(
        width: 420,
        height: MediaQuery.sizeOf(context).height * .4,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '姓名、别称或事件名称',
                prefixIcon: Icon(Icons.search),
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
            const SizedBox(height: 6),
            if (matches.isEmpty) const Text('没有找到匹配的人物或事件'),
            Expanded(
              child: ListView.builder(
                itemCount: matches.length,
                itemBuilder: (context, i) {
                  final node = matches[i], alias = matchingAlias(node);
                  return ListTile(
                    leading: Icon(_nodeIcon(node)),
                    title: Text(node.name),
                    subtitle: Text(
                      alias == null
                          ? _nodeType(node)
                          : '${_nodeType(node)} · 别称 $alias',
                    ),
                    onTap: () => Navigator.pop(context, node),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
