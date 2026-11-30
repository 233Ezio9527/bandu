import 'package:flutter/material.dart';

import '../data/window_appearance_preferences.dart';
import 'stable_slider.dart';
import 'window_appearance.dart';

Future<void> showWindowAppearanceSettings(BuildContext context) async {
  final appearance = WindowAppearance.of(context);
  final controller = appearance.controller;
  if (controller == null) return;
  await controller.initialize();
  if (!context.mounted) return;
  final initial = controller.settings;
  final recoveryRevision = controller.recoveryRevision;
  final rawTheme = WindowAppearance.rawTheme(Theme.of(context));
  final saved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.transparent,
    builder: (_) => WindowAppearance(
      // Keep recovery controls legible while the surrounding app previews.
      child: Theme(
        data: rawTheme,
        child: _WindowAppearanceDialog(controller: controller),
      ),
    ),
  );
  if (saved != true && recoveryRevision == controller.recoveryRevision) {
    controller.preview(initial);
  }
}

class _WindowAppearanceDialog extends StatefulWidget {
  const _WindowAppearanceDialog({required this.controller});
  final WindowAppearanceController controller;
  @override
  State<_WindowAppearanceDialog> createState() =>
      _WindowAppearanceDialogState();
}

class _WindowAppearanceDialogState extends State<_WindowAppearanceDialog> {
  late WindowAppearanceSettings value = widget.controller.settings;
  bool saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_appearanceChanged);
  }

  void _appearanceChanged() {
    if (mounted) setState(() => value = widget.controller.settings);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_appearanceChanged);
    super.dispose();
  }

  void preview(WindowAppearanceSettings next) {
    widget.controller.preview(next);
    setState(() => value = next);
  }

  Future<void> save() async {
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await widget.controller.preferences.save(value);
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (mounted) {
        setState(() {
          saving = false;
          error = '保存失败，请重试；取消可恢复原设置。';
        });
      }
    }
  }

  Widget slider(String title, double opacity, ValueChanged<double> changed) {
    final percent = ((1 - opacity) * 100).round().clamp(0, 100);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            Text('$percent%', style: Theme.of(context).textTheme.labelLarge),
          ],
        ),
        StableSlider(
          child: Slider(
            key: ValueKey('window-$title'),
            value: percent.toDouble(),
            min: 0,
            max: 100,
            divisions: 100,
            label: '$percent%',
            semanticFormatterCallback: (value) => '${value.round()}%透明',
            onChanged:
                saving ||
                    !widget.controller.ready ||
                    !widget.controller.supported
                ? null
                : (v) => changed((100 - v.round()) / 100),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !saving,
    child: AlertDialog(
      title: const Text('窗口透明度'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('拖动时可预览。数值越大，窗口越透明。'),
              const SizedBox(height: 20),
              slider(
                '背景透明度',
                value.backgroundOpacity,
                (v) => preview(
                  WindowAppearanceSettings(
                    backgroundOpacity: v,
                    fontOpacity: value.fontOpacity,
                  ),
                ),
              ),
              slider(
                '字体透明度',
                value.fontOpacity,
                (v) => preview(
                  WindowAppearanceSettings(
                    backgroundOpacity: value.backgroundOpacity,
                    fontOpacity: v,
                  ),
                ),
              ),
              const Text('背景包括标题栏和边框。图片、PDF 与漫画原页保留原有显示。'),
              const SizedBox(height: 12),
              const Text('需要恢复时，在窗口前台按 Ctrl + Alt + 0 即可恢复并保存默认值。'),
              if (widget.controller.error != null)
                Text(
                  widget.controller.error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving || !widget.controller.supported
              ? null
              : () => preview(const WindowAppearanceSettings()),
          child: const Text('恢复默认'),
        ),
        TextButton(
          onPressed: saving ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed:
              saving || !widget.controller.ready || !widget.controller.supported
              ? null
              : save,
          child: Text(saving ? '正在保存…' : '保存'),
        ),
      ],
    ),
  );
}
