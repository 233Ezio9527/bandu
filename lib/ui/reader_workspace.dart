import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../data/reader_experience.dart';

/// The two children remain keyed across direction changes. Fractions and
/// normalized toolbar coordinates never store device-specific pixel sizes.
class ReaderWorkspace extends StatelessWidget {
  const ReaderWorkspace({
    super.key,
    required this.value,
    required this.reader,
    required this.panel,
    required this.toolbar,
    required this.onChange,
    required this.onInteraction,
    required this.onSave,
    this.toolbarKey,
    this.shortViewportKey,
    this.showPanel = true,
    this.collapsedToolbar,
    this.toolbarColor,
    this.dividerColor,
    this.toolbarBottomInset = 0,
  });
  final GlobalKey? toolbarKey, shortViewportKey;
  final bool showPanel;
  final ReaderExperience value;
  final Widget reader, panel, toolbar;
  final Widget? collapsedToolbar;
  final Color? toolbarColor, dividerColor;

  /// Height of persistent controls at the bottom of the reader region.
  final double toolbarBottomInset;
  final ValueChanged<ReaderExperience> onChange;
  final ValueChanged<bool> onInteraction;
  final VoidCallback onSave;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final side = value.panelSide == 'auto'
          ? (Theme.of(context).platform == TargetPlatform.android ||
                    (box.maxWidth < 600 && box.maxHeight >= 400))
                ? 'bottom'
                : 'right'
          : value.panelSide;
      final horizontal = side == 'left' || side == 'right';
      final before = side == 'left' || side == 'top';
      // Keep book controls and some body content reachable at the native
      // minimum height. Only that unusually short layout needs an outer scroll.
      final dockHeight = _collapsed ? 42.0 : 50.0;
      final readerHeight =
          (value.chromeHidden ? 90 : 154) +
          MediaQuery.textScalerOf(context).scale(56) +
          (!showPanel && value.toolbarFloating ? 64 : 0);
      final minHeight = !showPanel || horizontal
          ? readerHeight
          : !value.panelExpanded
          ? readerHeight + 48
          : math.max(
              readerHeight + 130,
              (readerHeight + 10) / (1 - value.panelFraction),
            );
      final short =
          box.maxHeight - (value.toolbarFloating ? 0 : dockHeight) < minHeight;
      final floating = value.toolbarFloating && !short;
      final restoreBar = Visibility(
        key: const ValueKey('companion-panel-restore-bar'),
        visible: showPanel && !value.panelExpanded,
        child: SizedBox(
          width: horizontal ? 56 : null,
          height: horizontal ? null : 48,
          child: Material(
            color:
                toolbarColor ??
                Theme.of(context).colorScheme.surfaceContainerLow,
            child: Align(
              alignment: horizontal
                  ? Alignment.topCenter
                  : Alignment.centerRight,
              child: Tooltip(
                message: '展开伴读面板',
                child: TextButton(
                  key: const ValueKey('expand-companion-panel'),
                  onPressed: () {
                    onChange(value.copyWith(panelExpanded: true));
                    onSave();
                  },
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    padding: EdgeInsets.symmetric(
                      horizontal: horizontal ? 4 : 12,
                      vertical: horizontal ? 12 : 4,
                    ),
                  ),
                  child: horizontal
                      ? const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.chrome_reader_mode_outlined, size: 18),
                            SizedBox(height: 4),
                            Text('伴读', textAlign: TextAlign.center),
                          ],
                        )
                      : const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.chrome_reader_mode_outlined, size: 18),
                            SizedBox(width: 8),
                            Text('展开伴读'),
                          ],
                        ),
                ),
              ),
            ),
          ),
        ),
      );
      // The restore control owns space outside the reader and the draggable
      // toolbar's bounds. Window resizing and toolbar movement cannot cover it
      // or place it over the reader's chapter/font controls.
      final workspace = Flex(
        direction: horizontal ? Axis.horizontal : Axis.vertical,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (before) restoreBar,
          Expanded(
            key: const ValueKey('reader-workspace-surface'),
            child: LayoutBuilder(
              builder: (context, box) =>
                  _workspace(context, box, side, floating),
            ),
          ),
          if (!before) restoreBar,
        ],
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: !short
                ? workspace
                : SizedBox.expand(
                    key: shortViewportKey,
                    child: _ShortReaderViewport(
                      onInteraction: onInteraction,
                      child: SizedBox(height: minHeight, child: workspace),
                    ),
                  ),
          ),
          if (!floating) _dock(context),
        ],
      );
    },
  );

  bool get _collapsed => value.toolbarCollapsed || value.chromeHidden;

  void _toggleToolbar() {
    onChange(
      value.copyWith(
        toolbarCollapsed: !_collapsed,
        chromeHidden: false,
        toolbarX: value.toolbarFloating && !_collapsed
            ? (value.toolbarX < .5 ? 0 : 1)
            : value.toolbarX,
      ),
    );
    onSave();
  }

  Widget _toolbarToggle() => IconButton(
    key: ValueKey(
      _collapsed ? 'expand-reader-toolbar' : 'collapse-reader-toolbar',
    ),
    tooltip: _collapsed ? '展开工具条' : '收起工具条',
    onPressed: _toggleToolbar,
    style: IconButton.styleFrom(
      minimumSize: const Size(32, 36),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: EdgeInsets.zero,
    ),
    icon: Icon(
      _collapsed ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
    ),
  );

  Widget _dock(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      key: toolbarKey,
      color: toolbarColor ?? theme.colorScheme.surfaceContainerLow,
      shape: Border(top: BorderSide(color: dividerColor ?? theme.dividerColor)),
      child: SizedBox(
        height: _collapsed ? 42 : 50,
        child: Align(
          alignment: Alignment.center,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: _collapsed ? 260 : 460),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                children: [
                  Expanded(
                    child: _collapsed ? (collapsedToolbar ?? toolbar) : toolbar,
                  ),
                  const SizedBox(width: 6),
                  _toolbarToggle(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _workspace(
    BuildContext context,
    BoxConstraints box,
    String side,
    bool floating,
  ) {
    final horizontal = side == 'left' || side == 'right';
    final before = side == 'left' || side == 'top';
    final axis = horizontal ? box.maxWidth : box.maxHeight;
    final minimum = math.min(horizontal ? 220.0 : 120.0, axis * .4);
    final extent = (axis * value.panelFraction).clamp(minimum, axis * .55);
    final divider = GestureDetector(
      key: const ValueKey('panel-divider'),
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) => onInteraction(true),
      onPanUpdate: (d) {
        final delta =
            (horizontal ? d.delta.dx : d.delta.dy) * (before ? 1 : -1);
        onChange(
          value.copyWith(
            panelFraction: ((extent + delta) / axis).clamp(.2, .55),
          ),
        );
      },
      onPanEnd: (_) {
        onInteraction(false);
        onSave();
      },
      onPanCancel: () {
        onInteraction(false);
        onSave();
      },
      child: MouseRegion(
        cursor: horizontal
            ? SystemMouseCursors.resizeLeftRight
            : SystemMouseCursors.resizeUpDown,
        child: SizedBox(
          width: horizontal ? 10 : null,
          height: horizontal ? null : 10,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: Center(
                  child: SizedBox(
                    width: horizontal ? 1 : double.infinity,
                    height: horizontal ? double.infinity : 1,
                    child: ColoredBox(
                      color:
                          dividerColor ??
                          Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                ),
              ),
              Center(
                child: Container(
                  width: horizontal ? 2 : 24,
                  height: horizontal ? 24 : 2,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final panelBox = Visibility(
      visible: value.panelExpanded,
      maintainState: true,
      maintainAnimation: true,
      child: SizedBox(
        key: const ValueKey('companion-panel-region'),
        width: horizontal ? extent : null,
        height: horizontal ? null : extent,
        child: panel,
      ),
    );
    final panelDivider = Visibility(
      visible: value.panelExpanded,
      child: divider,
    );
    final Widget content = !showPanel
        ? reader
        : Flex(
            direction: horizontal ? Axis.horizontal : Axis.vertical,
            children: before
                ? [panelBox, panelDivider, Expanded(child: reader)]
                : [Expanded(child: reader), panelDivider, panelBox],
          );
    if (!floating) return content;
    final collapsed = _collapsed;
    final width = math.min(
      collapsed ? (value.chromeHidden ? 244.0 : 212.0) : 350.0,
      math.max(0.0, box.maxWidth - 16),
    );
    const height = 52.0;
    final panelBelow =
        showPanel && value.panelExpanded && !horizontal && !before;
    final readerBottom = box.maxHeight - (panelBelow ? extent + 10 : 0);
    final travelX = math.max(0.0, box.maxWidth - width - 16),
        travelY = math.max(
          0.0,
          box.maxHeight - height - 16 - (panelBelow ? 0 : toolbarBottomInset),
        );
    var toolbarTop = 8 + travelY * value.toolbarY;
    if (panelBelow && toolbarBottomInset > 0) {
      final footerTop = readerBottom - toolbarBottomInset;
      if (toolbarTop + height > footerTop - 8 &&
          toolbarTop < readerBottom + 8) {
        final above = footerTop - height - 8;
        final below = readerBottom + 8;
        final canUseAbove = above >= 8;
        final canUseBelow = below + height <= box.maxHeight - 8;
        if (canUseBelow &&
            (!canUseAbove ||
                (below - toolbarTop).abs() <= (above - toolbarTop).abs())) {
          toolbarTop = below;
        } else if (canUseAbove) {
          toolbarTop = above;
        }
      }
    }
    return Stack(
      children: [
        Positioned.fill(child: content),
        Positioned(
          left: 8 + travelX * value.toolbarX,
          top: toolbarTop,
          child: Material(
            key: toolbarKey,
            elevation: 2,
            shadowColor: Theme.of(context).shadowColor,
            surfaceTintColor: Colors.transparent,
            color:
                toolbarColor ??
                Theme.of(context).colorScheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(9),
              side: BorderSide(color: Theme.of(context).dividerColor),
            ),
            child: SizedBox(
              width: width,
              height: height,
              child: Row(
                children: [
                  GestureDetector(
                    key: const ValueKey('toolbar-drag-handle'),
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) => onInteraction(true),
                    onPanUpdate: (d) => onChange(
                      value.copyWith(
                        toolbarX: travelX == 0
                            ? 0
                            : (value.toolbarX + d.delta.dx / travelX).clamp(
                                0,
                                1,
                              ),
                        toolbarY: travelY == 0
                            ? 0
                            : (value.toolbarY + d.delta.dy / travelY).clamp(
                                0,
                                1,
                              ),
                      ),
                    ),
                    onPanEnd: (_) {
                      if (collapsed) {
                        onChange(
                          value.copyWith(toolbarX: value.toolbarX < .5 ? 0 : 1),
                        );
                      }
                      onInteraction(false);
                      onSave();
                    },
                    onPanCancel: () {
                      if (collapsed) {
                        onChange(
                          value.copyWith(toolbarX: value.toolbarX < .5 ? 0 : 1),
                        );
                      }
                      onInteraction(false);
                      onSave();
                    },
                    child: Tooltip(
                      message: '拖动工具条',
                      child: SizedBox(
                        width: collapsed ? 20 : 28,
                        height: height,
                        child: const Icon(Icons.drag_indicator, size: 20),
                      ),
                    ),
                  ),
                  if (collapsed) _toolbarToggle(),
                  Expanded(
                    child: collapsed
                        ? (collapsedToolbar ?? const SizedBox.shrink())
                        : toolbar,
                  ),
                  if (!collapsed) _toolbarToggle(),
                  const SizedBox(width: 4),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ShortReaderViewport extends StatefulWidget {
  const _ShortReaderViewport({
    required this.onInteraction,
    required this.child,
  });
  final ValueChanged<bool> onInteraction;
  final Widget child;
  @override
  State<_ShortReaderViewport> createState() => _ShortReaderViewportState();
}

class _ShortReaderViewportState extends State<_ShortReaderViewport> {
  final _scroll = ScrollController();
  bool _moving = false;

  void _activity(bool value) {
    if (value == _moving) return;
    _moving = value;
    widget.onInteraction(value);
  }

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    return NotificationListener<ScrollNotification>(
      onNotification: (notice) {
        if (notice.depth == 0) {
          if (notice is ScrollStartNotification) _activity(true);
          if (notice is ScrollEndNotification) _activity(false);
        }
        return false;
      },
      child: Scrollbar(
        controller: _scroll,
        thumbVisibility: true,
        child: ScrollConfiguration(
          behavior: behavior.copyWith(scrollbars: false),
          child: SingleChildScrollView(
            controller: _scroll,
            padding: const EdgeInsets.only(right: 12),
            child: ScrollConfiguration(behavior: behavior, child: widget.child),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    if (_moving) {
      final resume = widget.onInteraction;
      WidgetsBinding.instance.addPostFrameCallback((_) => resume(false));
    }
    _scroll.dispose();
    super.dispose();
  }
}
