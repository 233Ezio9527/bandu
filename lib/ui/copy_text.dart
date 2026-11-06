import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A temporarily unavailable system clipboard must not produce an unhandled
/// future from a menu or keyboard shortcut. Retry only known open/busy errors.
Future<bool> writeClipboardText(
  String text, {
  Future<void> Function(ClipboardData)? write,
  Future<void> Function(Duration)? delay,
}) async {
  final writer = write ?? Clipboard.setData;
  final wait = delay ?? (d) => Future<void>.delayed(d);
  const waits = [40, 100, 200, 350];
  for (var attempt = 0; attempt <= waits.length; attempt++) {
    try {
      await writer(ClipboardData(text: text));
      return true;
    } on PlatformException catch (e) {
      final message = '${e.code} ${e.message}'.toLowerCase();
      final transient =
          message.contains('clipboard') &&
          (message.contains('open') || message.contains('busy'));
      if (!transient || attempt == waits.length) {
        return false;
      }
      await wait(Duration(milliseconds: waits[attempt]));
    } on MissingPluginException {
      return false;
    }
  }
  return false;
}

Future<bool> copyTextForUser(BuildContext context, String text) async {
  final success = await writeClipboardText(text);
  if (!success && context.mounted) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('暂时无法写入系统剪贴板，请稍后再试。')));
  }
  return success;
}
