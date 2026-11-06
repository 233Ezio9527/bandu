import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../data/reader_experience.dart';
import 'window_appearance.dart';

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
    this.showPanel = true,
    this.collapsedToolbar,
    this.toolbarColor,
    this.dividerColor,
    this.toolbarBottomInset = 0,
  });
  final GlobalKey? toolbarKey;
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
  Widget build(BuildContext context) {
    final side = value.panelSide == 'auto'
        ? Theme.of(context).platform == TargetPlatform.android
              ? 'bottom'
              : 'right'
        : value.panelSide;
    final horizontal = side == 'left' || side == 'right';
    final before = side == 'left' || side == 'top';
    final restoreBar = Visibility(
      key: const ValueKey('companion-panel-restore-bar'),
      visible: showPanel && !value.panelExpanded,
      child: SizedBox(
        width: horizontal ? 56 : null,
        height: horizontal ? null : 48,
        child: Material(
          color:
              toolbarColor ??
              WindowAppearance.of(context).background(const Color(0xfff3f6f1)),
          child: Align(
            alignment: horizontal ? Alignment.topCenter : Alignment.centerRight,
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
                          Icon(Icons.auto_awesome_outlined, size: 18),
                          SizedBox(height: 4),
                          Text('展开\n伴读', textAlign: TextAlign.center),
                        ],
                      )
                    : const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.auto_awesome_outlined, size: 18),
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
    return Flex(
      direction: horizontal ? Axis.horizontal : Axis.vertical,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (before) restoreBar,
        Expanded(
          key: const ValueKey('reader-workspace-surface'),
          child: LayoutBuilder(
            builder: (context, box) => _workspace(context, box, side),
          ),
        ),
        if (!before) restoreBar,
      ],
    );
  }

  Widget _workspace(BuildContext context, BoxConstraints box, String side) {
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
          child: ColoredBox(
            color:
                dividerColor ??
                WindowAppearance.of(context)
                    .background(const Color(0xffd4ddd5)),
            child: Center(
              child: Icon(
                horizontal ? Icons.drag_indicator : Icons.drag_handle,
                size: 12,
              ),
            ),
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
    final collapsed = value.toolbarCollapsed || value.chromeHidden;
    final width = math.min(
      collapsed ? 196.0 : 350.0,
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
            elevation: 5,
            color:
                toolbarColor ??
                WindowAppearance.of(context)
                    .background(const Color(0xfff3f6f1)),
            borderRadius: BorderRadius.circular(18),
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
                  if (collapsed)
                    IconButton(
                      key: const ValueKey('expand-reader-toolbar'),
                      tooltip: '展开工具条',
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 44,
                      ),
                      padding: EdgeInsets.zero,
                      onPressed: () {
                        onChange(
                          value.copyWith(
                            toolbarCollapsed: false,
                            chromeHidden: false,
                          ),
                        );
                        onSave();
                      },
                      icon: const Icon(Icons.unfold_more, size: 20),
                    ),
                  Expanded(
                    child: collapsed
                        ? (collapsedToolbar ?? const SizedBox.shrink())
                        : toolbar,
                  ),
                  if (!collapsed)
                    IconButton(
                      key: const ValueKey('collapse-reader-toolbar'),
                      tooltip: '贴边收起工具条',
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      constraints: const BoxConstraints.tightFor(
                        width: 28,
                        height: 44,
                      ),
                      padding: EdgeInsets.zero,
                      onPressed: () {
                        onChange(
                          value.copyWith(
                            toolbarCollapsed: true,
                            toolbarX: value.toolbarX < .5 ? 0 : 1,
                          ),
                        );
                        onSave();
                      },
                      icon: const Icon(Icons.unfold_less, size: 18),
                    ),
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
