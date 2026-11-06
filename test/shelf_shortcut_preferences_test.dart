import 'dart:io';

import 'package:bandu_reader/data/shelf_shortcut_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late ShelfShortcutPreferences preferences;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-shelf-shortcuts-');
    preferences = ShelfShortcutPreferences(root);
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'new device defaults to R and retains a changed key after reload',
    () async {
      expect((await preferences.load()).poseCycleLetter, 'R');
      await preferences.save(const ShelfShortcutSettings(poseCycleLetter: 'G'));
      expect(
        (await ShelfShortcutPreferences(root).load()).poseCycleLetter,
        'G',
      );
    },
  );

  test(
    'restored libraries use their device container and ordered writes',
    () async {
      final first = ShelfShortcutPreferences(
        Directory(p.join(root.path, 'restored-libraries', 'restore-first')),
      );
      final second = ShelfShortcutPreferences(
        Directory(p.join(root.path, 'restored-libraries', 'restore-second')),
      );
      await Future.wait([
        first.save(const ShelfShortcutSettings(poseCycleLetter: 'T')),
        second.save(const ShelfShortcutSettings(poseCycleLetter: 'Y')),
      ]);
      expect((await preferences.load()).poseCycleLetter, 'Y');
      expect((await first.load()).poseCycleLetter, 'Y');
      expect((await second.load()).poseCycleLetter, 'Y');
      expect(
        await Directory(p.join(root.path, 'restored-libraries')).exists(),
        isFalse,
      );
    },
  );

  test(
    'invalid and reserved keys cannot replace an existing preference',
    () async {
      await preferences.save(const ShelfShortcutSettings(poseCycleLetter: 'A'));
      for (final letter in [
        '',
        'r',
        '1',
        'Escape',
        'Tab',
        'ArrowLeft',
        'Ctrl+R',
        '中',
      ]) {
        await expectLater(
          preferences.save(ShelfShortcutSettings(poseCycleLetter: letter)),
          throwsArgumentError,
        );
        expect((await preferences.load()).poseCycleLetter, 'A');
      }
      await preferences.save(const ShelfShortcutSettings(poseCycleLetter: 'Z'));
      expect((await preferences.load()).poseCycleLetter, 'Z');
    },
  );

  test('malformed, future and oversized device files fall back to R', () async {
    final file = File(p.join(root.path, 'device-shelf-shortcuts.json'));
    for (final content in [
      '{',
      '[]',
      '{"version":2,"poseCycleLetter":"T"}',
      '{"version":1,"poseCycleLetter":"Escape"}',
      '{"version":1,"poseCycleLetter":null}',
      '${' ' * 2048}{"version":1,"poseCycleLetter":"T"}',
    ]) {
      await file.writeAsString(content);
      expect((await preferences.load()).poseCycleLetter, 'R');
    }
    await preferences.save(const ShelfShortcutSettings(poseCycleLetter: 'B'));
    expect((await preferences.load()).poseCycleLetter, 'B');
  });

  test(
    'failed filesystem save leaves no pending file and allows retry',
    () async {
      final occupied = Directory(
        p.join(root.path, 'device-shelf-shortcuts.json'),
      );
      await occupied.create();
      await File(p.join(occupied.path, 'keep.txt')).writeAsString('keep');
      await expectLater(
        preferences.save(const ShelfShortcutSettings(poseCycleLetter: 'Q')),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        (await root.list().toList()).any(
          (entry) => entry.path.endsWith('.pending'),
        ),
        isFalse,
      );
      await occupied.delete(recursive: true);
      await preferences.save(const ShelfShortcutSettings(poseCycleLetter: 'Q'));
      expect((await preferences.load()).poseCycleLetter, 'Q');
    },
  );
}
