import 'dart:io';

import 'package:bandu_reader/core/local_font.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/ui/local_font_loader.dart';
import 'package:bandu_reader/ui/reading_preferences.dart';
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/picker_stub.dart';
import 'helpers/real_ui_wait.dart';
import 'helpers/reveal_control.dart';

void main() {
  setUp(() => FilePicker.platform = FixturePicker([]));
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final size in [
      const Size(393, 852),
      const Size(852, 393),
      const Size(800, 1280),
      const Size(1280, 800),
    ]) {
      testWidgets('local font import, preview and save at $size / $platform', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        final bytes = (await tester.runAsync(
          () => File('assets/fonts/BanduReportSC-Regular.ttf').readAsBytes(),
        ))!;
        final picker = FixturePicker([
          PlatformFile(
            name: '测试字体.ttf',
            size: bytes.length,
            readStream: Stream.value(bytes),
          ),
        ]);
        FilePicker.platform = picker;
        var registered = 0;
        final session = LocalFontSession(
          register: (_, _) async {
            registered++;
          },
        );
        ReadingOptions? saved;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: platform),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    saved = await Navigator.push<ReadingOptions>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ReadingPreferencesPage(
                          initial: const ReadingOptions(),
                          fontSize: 20,
                          store: store,
                          fontSession: session,
                        ),
                      ),
                    );
                  },
                  child: const Text('打开排版'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开排版'));
        await tester.pumpAndSettle();
        final import = find.byKey(const ValueKey('import-local-font'));
        await revealControl(tester, import);
        await tester.tap(import);
        await waitForRealUi(
          tester,
          () =>
              find.text('测试字体.ttf').evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        expect(registered, 1);
        expect(picker.withDataSeen, false);
        expect(picker.readStreamSeen, true);
        final select = tester.widget<DropdownButtonFormField<String>>(
          find.byKey(const ValueKey('reading-font')),
        );
        expect(isLocalFont(select.initialValue!), true);
        final previewFinder = find.textContaining('清晨，银狐停在石桥旁。');
        await revealControl(tester, previewFinder);
        final preview = tester.widget<Text>(previewFinder);
        expect(
          preview.style!.fontFamily,
          localFontFamily(select.initialValue!),
        );
        final save = find.byKey(const ValueKey('save-reading-options'));
        await revealControl(tester, save);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(saved!.font, select.initialValue);
        expect((await store.localFonts()).length, 1);
        expect((await store.usageTotals()).attempts, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await store.close();
      });
    }
  }
  testWidgets(
    'oversized selected font is rejected before reading or registering',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      var read = false, loaded = false;
      Stream<List<int>> source() async* {
        read = true;
        yield [1];
      }

      FilePicker.platform = FixturePicker([
        PlatformFile(
          name: '巨大.ttf',
          size: localFontMaxBytes + 1,
          readStream: source(),
        ),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: ReadingPreferencesPage(
            initial: const ReadingOptions(),
            fontSize: 20,
            store: store,
            fontSession: LocalFontSession(
              register: (_, _) async {
                loaded = true;
              },
            ),
          ),
        ),
      );
      final import = find.byKey(const ValueKey('import-local-font'));
      await revealControl(tester, import);
      await tester.tap(import);
      await waitForRealUi(
        tester,
        () => find
            .byKey(const ValueKey('local-font-error'))
            .evaluate()
            .isNotEmpty,
      );
      expect(read, false);
      expect(loaded, false);
      expect(await store.localFonts(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );
}
