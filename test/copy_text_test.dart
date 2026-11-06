import 'package:bandu_reader/ui/copy_text.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('busy clipboard retries preserve the requested text and complete once successful', () async {
    final writes = <String?>[], waits = <Duration>[];
    final ok = await writeClipboardText(
      '过滤后的原文',
      write: (data) async {
        writes.add(data.text);
        if (writes.length < 3) {
          throw PlatformException(
            code: 'Clipboard error',
            message: 'Unable to open clipboard',
            details: 5,
          );
        }
      },
      delay: (d) async => waits.add(d),
    );
    expect(ok, true);
    expect(writes, ['过滤后的原文', '过滤后的原文', '过滤后的原文']);
    expect(waits, [
      const Duration(milliseconds: 40),
      const Duration(milliseconds: 100),
    ]);
  });
  test('persistent busy and configuration errors return failure with bounded attempts', () async {
    var attempts = 0;
    final busy = await writeClipboardText(
      '原文',
      write: (_) async {
        attempts++;
        throw PlatformException(
          code: 'Clipboard error',
          message: 'Unable to open clipboard',
        );
      },
      delay: (_) async {},
    );
    expect(busy, false);
    expect(attempts, 5);
    attempts = 0;
    final denied = await writeClipboardText(
      '原文',
      write: (_) async {
        attempts++;
        throw PlatformException(code: 'permission_denied');
      },
      delay: (_) async {},
    );
    expect(denied, false);
    expect(attempts, 1);
  });
  test('missing clipboard implementation returns failure instead of an unhandled future', () async {
    expect(
      await writeClipboardText(
        '原文',
        write: (_) async => throw MissingPluginException(),
      ),
      false,
    );
  });
}
