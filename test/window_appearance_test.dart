import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/window_appearance_preferences.dart';
import 'package:bandu_reader/ui/reader_palette.dart';
import 'package:bandu_reader/ui/window_appearance.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void expectSettings(
  WindowAppearanceSettings value,
  double background,
  double font,
) {
  expect(value.backgroundOpacity, background);
  expect(value.fontOpacity, font);
}

WindowAppearance appearance(double background, double font) => WindowAppearance(
  settings: WindowAppearanceSettings(
    backgroundOpacity: background,
    fontOpacity: font,
  ),
  child: const SizedBox.shrink(),
);

void main() {
  group('device appearance persistence', () {
    late Directory root;
    late WindowAppearancePreferences preferences;
    late File file;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('bandu-window-appearance-');
      preferences = WindowAppearancePreferences(root);
      file = File(p.join(root.path, 'device-window-appearance.json'));
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    test(
      'missing settings are opaque and independent values survive reload',
      () async {
        expectSettings(await preferences.load(), 1, 1);
        await preferences.save(
          const WindowAppearanceSettings(
            backgroundOpacity: .42,
            fontOpacity: .83,
          ),
        );
        expectSettings(
          await WindowAppearancePreferences(root).load(),
          .42,
          .83,
        );
        final data =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(data['version'], 1);
        expect(data['backgroundOpacity'], .42);
        expect(data['fontOpacity'], .83);
      },
    );

    test('boundary settings are accepted and reset is persistent', () async {
      await preferences.save(
        const WindowAppearanceSettings(backgroundOpacity: 0, fontOpacity: 1),
      );
      expectSettings(await preferences.load(), 0, 1);
      await preferences.save(
        const WindowAppearanceSettings(backgroundOpacity: 1, fontOpacity: 0),
      );
      expectSettings(await preferences.load(), 1, 0);
      await preferences.save(
        const WindowAppearanceSettings(backgroundOpacity: 0, fontOpacity: 0),
      );
      expectSettings(await WindowAppearancePreferences(root).load(), 0, 0);
      await preferences.save(
        const WindowAppearanceSettings(
          backgroundOpacity: .01,
          fontOpacity: .09,
        ),
      );
      expectSettings(await preferences.load(), .01, .09);
      await preferences.save(const WindowAppearanceSettings());
      expectSettings(await WindowAppearancePreferences(root).load(), 1, 1);
    });

    test(
      'invalid values cannot replace a valid file or poison later saves',
      () async {
        await preferences.save(
          const WindowAppearanceSettings(
            backgroundOpacity: .4,
            fontOpacity: .8,
          ),
        );
        final original = await file.readAsString();
        for (final invalid in [
          double.nan,
          double.infinity,
          double.negativeInfinity,
          -1.0,
          -.001,
          1.001,
        ]) {
          for (final value in [
            WindowAppearanceSettings(backgroundOpacity: invalid),
            WindowAppearanceSettings(fontOpacity: invalid),
          ]) {
            expect(value.validate, throwsArgumentError);
            await expectLater(preferences.save(value), throwsArgumentError);
            expect(await file.readAsString(), original);
            expectSettings(await preferences.load(), .4, .8);
          }
        }
        await preferences.save(
          const WindowAppearanceSettings(
            backgroundOpacity: .6,
            fontOpacity: .9,
          ),
        );
        expectSettings(await preferences.load(), .6, .9);
      },
    );

    test(
      'restored libraries share the device settings and ordered writes',
      () async {
        final first = WindowAppearancePreferences(
          Directory(p.join(root.path, 'restored-libraries', 'restore-first')),
        );
        final second = WindowAppearancePreferences(
          Directory(p.join(root.path, 'restored-libraries', 'restore-second')),
        );
        await Future.wait([
          first.save(
            const WindowAppearanceSettings(
              backgroundOpacity: .3,
              fontOpacity: .6,
            ),
          ),
          second.save(
            const WindowAppearanceSettings(
              backgroundOpacity: .7,
              fontOpacity: .9,
            ),
          ),
        ]);
        expectSettings(await preferences.load(), .7, .9);
        expectSettings(await first.load(), .7, .9);
        expectSettings(await second.load(), .7, .9);
        expect(
          await Directory(p.join(root.path, 'restored-libraries')).exists(),
          isFalse,
        );
      },
    );

    test(
      'concurrent instances expose whole settings in invocation order',
      () async {
        final second = WindowAppearancePreferences(root);
        final firstSave = preferences.save(
          const WindowAppearanceSettings(
            backgroundOpacity: .2,
            fontOpacity: .3,
          ),
        );
        final middleRead = second.load();
        final lastSave = second.save(
          const WindowAppearanceSettings(
            backgroundOpacity: .8,
            fontOpacity: .9,
          ),
        );
        await firstSave;
        expectSettings(await middleRead, .2, .3);
        await lastSave;
        expectSettings(await preferences.load(), .8, .9);
        expect(
          (await root.list().toList()).where(
            (e) => e.path.endsWith('.pending'),
          ),
          isEmpty,
        );
      },
    );

    test('corrupt, unsupported and oversized files fall back without rewriting', () async {
      for (final content in [
        '{',
        '[]',
        'null',
        '{"version":2,"backgroundOpacity":0.4,"fontOpacity":0.8}',
        '{"version":1,"backgroundOpacity":"0.4","fontOpacity":0.8}',
        '{"version":1,"backgroundOpacity":0.4}',
        '{"version":1,"backgroundOpacity":0.4,"fontOpacity":null}',
        '{"version":1,"backgroundOpacity":-0.001,"fontOpacity":0.8}',
        '{"version":1,"backgroundOpacity":0.4,"fontOpacity":1.1}',
        '{"version":1,"backgroundOpacity":1e999,"fontOpacity":0.8}',
        '${' ' * 2048}{"version":1,"backgroundOpacity":0.4,"fontOpacity":0.8}',
      ]) {
        await file.writeAsString(content);
        expectSettings(await preferences.load(), 1, 1);
        expect(await file.readAsString(), content);
      }
      await preferences.save(
        const WindowAppearanceSettings(backgroundOpacity: .4, fontOpacity: .8),
      );
      expectSettings(await preferences.load(), .4, .8);
    });

    test(
      'filesystem failure cleans temporary files and allows a retry',
      () async {
        final occupied = Directory(file.path);
        await occupied.create();
        final sentinel = File(p.join(occupied.path, 'keep.txt'));
        await sentinel.writeAsString('keep');
        await expectLater(
          preferences.save(
            const WindowAppearanceSettings(
              backgroundOpacity: .4,
              fontOpacity: .8,
            ),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await sentinel.readAsString(), 'keep');
        expect(
          (await root.list().toList()).where(
            (e) => e.path.endsWith('.pending'),
          ),
          isEmpty,
        );
        expectSettings(await preferences.load(), 1, 1);
        await occupied.delete(recursive: true);
        await preferences.save(
          const WindowAppearanceSettings(
            backgroundOpacity: .5,
            fontOpacity: .7,
          ),
        );
        expectSettings(await preferences.load(), .5, .7);
      },
    );
  });

  group('independent background and glyph alpha', () {
    test('custom text colours retain RGB, alpha and typography', () {
      final original = ThemeData(
        textTheme: const TextTheme(
          displayLarge: TextStyle(color: Color(0x604020a0), fontSize: 48),
          titleMedium: TextStyle(
            color: Color(0x80bd3010),
            fontWeight: FontWeight.w700,
          ),
          bodyMedium: TextStyle(color: Color(0xc0108050), height: 1.9),
          labelSmall: TextStyle(color: Color(0xa0415080), letterSpacing: 2),
        ),
        primaryTextTheme: const TextTheme(
          bodyMedium: TextStyle(color: Color(0x904f3080), fontSize: 19),
        ),
      );
      final changed = appearance(.2, .6).theme(original);
      final pairs = [
        (original.textTheme.displayLarge!, changed.textTheme.displayLarge!),
        (original.textTheme.titleMedium!, changed.textTheme.titleMedium!),
        (original.textTheme.bodyMedium!, changed.textTheme.bodyMedium!),
        (original.textTheme.labelSmall!, changed.textTheme.labelSmall!),
        (
          original.primaryTextTheme.bodyMedium!,
          changed.primaryTextTheme.bodyMedium!,
        ),
      ];
      for (final (before, after) in pairs) {
        expect(
          after.color,
          before.color!.withValues(alpha: before.color!.a * .6),
        );
        expect(after.fontSize, before.fontSize);
        expect(after.fontWeight, before.fontWeight);
        expect(after.height, before.height);
        expect(after.letterSpacing, before.letterSpacing);
      }
      final reapplied = appearance(.9, .6).theme(changed);
      expect(reapplied.textTheme, changed.textTheme);
      expect(reapplied.primaryTextTheme, changed.primaryTextTheme);
    });

    test(
      'opaque defaults preserve the exact theme and restore it after fading',
      () {
        final original = ThemeData(
          scaffoldBackgroundColor: const Color(0xa0807060),
          textTheme: const TextTheme(
            bodyMedium: TextStyle(color: Color(0x80504030)),
          ),
          appBarTheme: const AppBarThemeData(
            backgroundColor: Color(0xff263448),
            surfaceTintColor: Color(0x606080a0),
            elevation: 7,
          ),
          filledButtonTheme: FilledButtonThemeData(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xff164860),
              padding: const EdgeInsets.symmetric(horizontal: 31),
            ),
          ),
        );
        expect(appearance(1, 1).theme(original), same(original));
        final faded = appearance(.3, .7).theme(original);
        expect(appearance(1, 1).theme(faded), same(original));
      },
    );

    test(
      'alpha factors preserve RGB, existing transparency and independence',
      () {
        const color = Color(0x80446688);
        final value = appearance(.25, .8);
        final background = value.background(color);
        final foreground = value.foreground(color);
        expect(background.a, closeTo(color.a * .25, 1e-8));
        expect(foreground.a, closeTo(color.a * .8, 1e-8));
        for (final converted in [background, foreground]) {
          expect(converted.r, color.r);
          expect(converted.g, color.g);
          expect(converted.b, color.b);
        }
        expect(appearance(.9, .8).foreground(color), foreground);
        expect(appearance(.25, .1).background(color), background);
        expect(value.background(Colors.transparent).a, 0);
        expect(value.foreground(Colors.transparent).a, 0);
        expect(appearance(1, 1).background(color), color);
        expect(appearance(1, 1).foreground(color), color);
        expect(appearance(0, 1).background(color).a, 0);
        expect(appearance(0, 1).foreground(color), color);
        expect(appearance(1, 0).background(color), color);
        expect(appearance(1, 0).foreground(color).a, 0);
        expect(appearance(0, 0).background(color).a, 0);
        expect(appearance(0, 0).foreground(color).a, 0);
      },
    );

    test('reapplying a theme uses original alpha rather than fading twice', () {
      final original = ThemeData(
        scaffoldBackgroundColor: const Color(0x80446688),
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.green).copyWith(
          surface: const Color(0xc0abcdef),
          onSurface: const Color(0x80445566),
        ),
      );
      final value = appearance(.4, .7);
      final once = value.theme(original);
      final twice = value.theme(once);
      expect(WindowAppearance.rawTheme(once), same(original));
      expect(
        once.scaffoldBackgroundColor.a,
        closeTo(original.scaffoldBackgroundColor.a * .4, 1e-8),
      );
      expect(twice.scaffoldBackgroundColor, once.scaffoldBackgroundColor);
      expect(twice.colorScheme.surface, once.colorScheme.surface);
      expect(twice.colorScheme.onSurface, once.colorScheme.onSurface);
      expect(
        twice.textTheme.bodyMedium?.color,
        once.textTheme.bodyMedium?.color,
      );
      final changed = appearance(.8, .2).theme(twice);
      expect(
        changed.colorScheme.surface.a,
        closeTo(original.colorScheme.surface.a * .8, 1e-8),
      );
      expect(
        changed.colorScheme.onSurface.a,
        closeTo(original.colorScheme.onSurface.a * .2, 1e-8),
      );
      final restored = appearance(1, 1).theme(changed);
      expect(
        restored.scaffoldBackgroundColor,
        original.scaffoldBackgroundColor,
      );
      expect(restored.colorScheme.onSurface, original.colorScheme.onSurface);
    });

    test(
      'buttons and reading palette separate their foreground and background',
      () {
        final original = ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.green),
        );
        final value = appearance(.3, .8);
        final appTheme = value.theme(original);
        final fill = appTheme.filledButtonTheme.style!;
        expect(fill.backgroundColor!.resolve({})!.a, closeTo(.3, 1e-8));
        expect(fill.foregroundColor!.resolve({})!.a, closeTo(.8, 1e-8));
        final palette = ReaderPalette.resolve(
          const ReadingOptions(background: 0xff182030, foreground: 0xffdacba9),
          WindowAppearance.rawTheme(appTheme),
        ).transform(value);
        expect(palette.chrome, const Color(0xff182030).withValues(alpha: .3));
        expect(palette.panel.a, closeTo(.3, 1e-8));
        expect(palette.toolbar.a, closeTo(.3, 1e-8));
        expect(palette.theme.colorScheme.surface, palette.chrome);
        expect(
          palette.theme.colorScheme.onSurface,
          const Color(0xffdacba9).withValues(alpha: .8),
        );
        expect(
          palette.theme.textTheme.bodyMedium?.color,
          palette.theme.colorScheme.onSurface,
        );
        final reapplied = value.theme(palette.theme);
        expect(reapplied.colorScheme.surface, palette.chrome);
        expect(
          reapplied.colorScheme.onSurface,
          palette.theme.colorScheme.onSurface,
        );
        expect(
          WindowAppearance.rawTheme(palette.theme).colorScheme.surface,
          const Color(0xff182030),
        );
      },
    );
  });
}
