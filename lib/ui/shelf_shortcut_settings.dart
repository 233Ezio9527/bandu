import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/shelf_shortcut_preferences.dart';

LogicalKeyboardKey shelfPoseCycleKey(ShelfShortcutSettings settings) {
  settings.validate();
  return LogicalKeyboardKey(
    settings.poseCycleLetter.toLowerCase().codeUnitAt(0),
  );
}

/// Returns the new device setting only after it has been saved successfully.
Future<ShelfShortcutSettings?> showShelfShortcutSettingsDialog(
  BuildContext context, {
  required ShelfShortcutSettings initial,
  required ShelfShortcutPreferences preferences,
}) => showDialog<ShelfShortcutSettings>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      ShelfShortcutSettingsDialog(initial: initial, preferences: preferences),
);

class ShelfShortcutSettingsDialog extends StatefulWidget {
  const ShelfShortcutSettingsDialog({
    super.key,
    required this.initial,
    required this.preferences,
  });

  final ShelfShortcutSettings initial;
  final ShelfShortcutPreferences preferences;

  @override
  State<ShelfShortcutSettingsDialog> createState() =>
      _ShelfShortcutSettingsDialogState();
}

class _ShelfShortcutSettingsDialogState
    extends State<ShelfShortcutSettingsDialog> {
  final _captureFocus = FocusNode(debugLabel: 'shelf shortcut capture');
  late String _letter = widget.initial.poseCycleLetter;
  bool _capturing = false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _captureFocus.dispose();
    super.dispose();
  }

  void _startCapture() {
    setState(() {
      _capturing = true;
      _error = null;
    });
    _captureFocus.requestFocus();
  }

  KeyEventResult _captureKey(FocusNode node, KeyEvent event) {
    if (!_capturing) return KeyEventResult.ignored;
    // Consume key-up/repeat events without recording a second shortcut.
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.tab) {
      setState(() {
        _capturing = false;
        _error = null;
      });
      return key == LogicalKeyboardKey.tab
          ? KeyEventResult.ignored
          : KeyEventResult.handled;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed ||
        key.keyId < LogicalKeyboardKey.keyA.keyId ||
        key.keyId > LogicalKeyboardKey.keyZ.keyId) {
      setState(() => _error = '请按一个 A–Z 字母，不使用组合键。');
      return KeyEventResult.handled;
    }
    setState(() {
      _letter = String.fromCharCode(key.keyId).toUpperCase();
      _capturing = false;
      _error = null;
    });
    return KeyEventResult.handled;
  }

  Future<void> _save() async {
    if (_saving || _capturing) return;
    final settings = ShelfShortcutSettings(poseCycleLetter: _letter);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.preferences.save(settings);
      if (mounted) Navigator.of(context).pop(settings);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '快捷键保存失败，请重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: const Text('书架快捷键'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Focus(
            focusNode: _captureFocus,
            skipTraversal: true,
            onKeyEvent: _captureKey,
            onFocusChange: (focused) {
              if (!focused && _capturing && mounted) {
                setState(() => _capturing = false);
              }
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('切换书籍摆放姿态'),
                const SizedBox(height: 8),
                const Text('拖动书籍时按下快捷键，循环切换竖放、横放和斜放。'),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton(
                    onPressed: _saving ? null : _startCapture,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(_capturing ? '请按字母键…' : '$_letter · 点击更改'),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _capturing
                        ? '按 A–Z 单个字母录制；Esc 取消录制。'
                        : '仅接受 A–Z 单个字母。此设置保存在当前设备。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  onPressed: _saving
                      ? null
                      : () => setState(() {
                          _letter = 'R';
                          _capturing = false;
                          _error = null;
                        }),
                  child: const Text('恢复默认 R'),
                ),
                if (_error != null)
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving || _capturing ? null : _save,
          child: Text(_saving ? '正在保存…' : '保存'),
        ),
      ],
    ),
  );
}
