import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ui/companion_settings.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase, closeTestStore;
import 'helpers/reveal_control.dart';

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  test('idea mode templates copy preferences while preserving target access and routing', () {
    final applied = applyCompanionPreferences(
      const CompanionSettings(
        profileId: 'target',
        strict: true,
        historicalRead: false,
      ),
      const CompanionSettings(
        profileId: 'other',
        strict: false,
        historicalRead: true,
        ideaMode: '质疑检查',
      ),
    );
    expect(applied.ideaMode, '质疑检查');
    expect(applied.profileId, 'target');
    expect(applied.strict, true);
    expect(applied.historicalRead, false);
    expect(applied.copyWith(recall: false).ideaMode, '质疑检查');
  });
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets('per-book idea inclination saves with keyboard at $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = FakeViewPadding(
        bottom: size.width < 900 ? 180 : 0,
      );
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.view.resetViewInsets();
      });
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final repository = AiRepository(store),
          book = await store.addBook('银狐', '/synthetic.txt'),
          other = await store.addBook('其他书', '/other.txt');
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => CompanionSettingsPage(
                        repository: repository,
                        bookId: book,
                      ),
                    ),
                  ),
                  child: const Text('设置'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('设置'));
        await settleDatabase(tester);
        final mode = find.byKey(const ValueKey('idea-discussion-mode'));
        await revealControl(tester, mode);
        await tester.tap(mode);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('质疑检查').last);
        await tester.tap(find.text('质疑检查').last);
        await tester.pumpAndSettle();
        final save = find.widgetWithText(FilledButton, '保存本书设置');
        await revealControl(tester, save);
        await tester.tap(save);
        await settleDatabase(tester);
        expect(find.text('设置'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.runAsync(() async {
          expect((await repository.settings(book)).ideaMode, '质疑检查');
          expect((await repository.settings(other)).ideaMode, '讨论完善');
          expect((await repository.settings(book)).strict, true);
          expect((await store.usageTotals()).attempts, 0);
        });
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await closeTestStore(tester, store);
      }
    });
  }
}
