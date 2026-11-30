import 'dart:async';

import 'package:flutter/material.dart';

import 'window_appearance.dart';

/// Lives above the Navigator so window controls stay available on every page.
/// The native host keeps resize hit regions and uses the same alpha surface.
class DesktopWindowFrame extends StatelessWidget {
  const DesktopWindowFrame({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final appearance = WindowAppearance.of(context);
    final controller = appearance.controller;
    final theme = Theme.of(context);
    final raw = WindowAppearance.rawTheme(theme);
    // Caption tooltips need an overlay above the Navigator; keep this wrapper
    // stable while the native host initializes or falls back to its own frame.
    return Overlay.wrap(
      child: Column(
        children: [
          if (controller != null && controller.customFrameEnabled)
            Material(
              color: appearance.background(raw.colorScheme.surfaceContainer),
              child: SizedBox(
                height: 32,
                child: Row(
                  children: [
                    Expanded(
                      child: MouseRegion(
                        cursor: SystemMouseCursors.move,
                        child: GestureDetector(
                          key: const ValueKey('desktop-window-drag-region'),
                          behavior: HitTestBehavior.opaque,
                          onPanStart: (_) => unawaited(
                            controller.windowAction('startDragging'),
                          ),
                          onDoubleTap: () => unawaited(
                            controller.windowAction('toggleMaximize'),
                          ),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              child: Text(
                                '伴读',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: appearance.foreground(
                                    raw.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (controller.error != null)
                      Tooltip(
                        message: controller.error!,
                        child: const Icon(Icons.info_outline, size: 16),
                      ),
                    _CaptionButton(
                      label: '最小化',
                      icon: Icons.remove,
                      onPressed: () =>
                          unawaited(controller.windowAction('minimize')),
                    ),
                    _CaptionButton(
                      label: controller.maximized ? '还原窗口' : '最大化',
                      icon: controller.maximized
                          ? Icons.filter_none
                          : Icons.crop_square,
                      onPressed: () =>
                          unawaited(controller.windowAction('toggleMaximize')),
                    ),
                    _CaptionButton(
                      label: '关闭窗口',
                      icon: Icons.close,
                      onPressed: () =>
                          unawaited(controller.windowAction('close')),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            key: const ValueKey('desktop-client-area'),
            // Routes use the content viewport, excluding the custom caption.
            child: LayoutBuilder(
              builder: (context, constraints) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  size: Size(constraints.maxWidth, constraints.maxHeight),
                ),
                child: child,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CaptionButton extends StatelessWidget {
  const _CaptionButton({
    required this.label,
    required this.icon,
    required this.onPressed,
  });
  final String label;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 44,
    height: 32,
    child: IconButton(
      key: ValueKey('desktop-$label'),
      tooltip: label,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 44, height: 32),
      style: IconButton.styleFrom(
        shape: const RoundedRectangleBorder(),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(icon, size: 16),
      onPressed: onPressed,
    ),
  );
}
