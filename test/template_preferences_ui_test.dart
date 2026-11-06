import 'dart:io';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/reading_options.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/companion_templates.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:bandu_reader/ui/template_field_dialog.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_workflow_test.dart' show settleDatabase;

void main() {
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'template field preview chooses only layout and cancellation has no result at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final entry = CompanionTemplateEntry(
          name: '预览',
          ai: const CompanionSettings(prompt: '模板提示'),
          reading: const ReadingOptions(font: 'serif', margin: 38),
          fontSize: 26,
          fields: {
            ...templateAiFields,
            ...templateReadingFields,
            TemplateField.analysisMode,
          },
        );
        Set<TemplateField>? result;
        var completed = false;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    result = await showTemplateFieldSelection(context, entry);
                    completed = true;
                  },
                  child: const Text('选择字段'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('选择字段'));
        await tester.pumpAndSettle();
        expect(find.textContaining('接口、密钥'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('template-fields-reading-only')),
        );
        await tester.pump();
        final field = find.byKey(const ValueKey('template-field-fontSize'));
        await tester.scrollUntilVisible(
          field,
          180,
          scrollable: find
              .descendant(
                of: find.byKey(const ValueKey('template-fields-list')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(tester.widget<CheckboxListTile>(field).value, true);
        expect(find.text('26'), findsOneWidget);
        await Scrollable.ensureVisible(tester.element(field), alignment: .5);
        await tester.pumpAndSettle();
        expect(field.hitTestable(), findsOneWidget);
        await tester.tap(field);
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('template-fields-confirm')));
        await tester.pumpAndSettle();
        expect(completed, true);
        expect(
          result,
          templateReadingFields.difference({TemplateField.fontSize}),
        );
        completed = false;
        await tester.tap(find.text('选择字段'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(completed, true);
        expect(result, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'actual template page saves layout snapshot and sets or cancels the new-book default',
    (tester) async {
      final store = ReaderStore.forTest(NativeDatabase.memory());
      final ai = AiRepository(store),
          templates = CompanionTemplateRepository(AiRepository(store));
      final id = await store.addBook('当前书', 'synthetic.txt');
      await store.saveReadingState(
        id,
        const ReadingState(offset: 0, fontSize: 26),
        recordRead: false,
      );
      await ShelfRepository(
        store,
        Directory.systemTemp,
      ).saveReading(id, const ReadingOptions(font: 'serif', margin: 38));
      await tester.pumpWidget(
        MaterialApp(
          home: CompanionTemplatesPage(
            repository: ai,
            bookId: id,
            value: const CompanionSettings(
              prompt: '不选的AI字段',
              profileId: 'source-api',
              strict: false,
            ),
          ),
        ),
      );
      await settleDatabase(tester);
      await tester.enterText(
        find.byKey(const ValueKey('template-name')),
        '阅读排版',
      );
      await tester.tap(find.text('将当前偏好保存为模板'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('template-fields-reading-only')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('template-fields-confirm')));
      await settleDatabase(tester);
      final saved = (await templates.entries()).single;
      expect(saved.fields, templateReadingFields);
      expect(saved.fontSize, 26);
      expect(saved.reading.margin, 38);
      expect(saved.ai.prompt, const CompanionSettings().prompt);
      expect(saved.ai.profileId, isNull);
      await tester.ensureVisible(
        find.byKey(const ValueKey('template-default-阅读排版')),
      );
      await tester.tap(find.byKey(const ValueKey('template-default-阅读排版')));
      await settleDatabase(tester);
      expect((await templates.defaultEntry())!.name, '阅读排版');
      await store.saveReadingState(
        id,
        const ReadingState(offset: 0, fontSize: 18),
        recordRead: false,
      );
      expect(
        (await templates.defaultEntry())!.fontSize,
        26,
        reason: 'saved template is an independent snapshot',
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('template-clear-default')),
      );
      await tester.tap(find.byKey(const ValueKey('template-clear-default')));
      await settleDatabase(tester);
      expect(await templates.defaultEntry(), isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await store.close();
    },
  );

  testWidgets(
    'batch import previews default fields and lets each file opt out without mutating the shared settings',
    (tester) async {
      final entry = CompanionTemplateEntry(
        name: '默认模板',
        ai: const CompanionSettings(prompt: '可见模板提示'),
        fontSize: 26,
        analysisMode: 'full',
        fields: {
          TemplateField.prompt,
          TemplateField.fontSize,
          TemplateField.analysisMode,
        },
        isDefault: true,
      );
      ImportReviewSettings? shared;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async => shared = await showImportBatchSettings(
                  context,
                  ['甲.txt', '乙.txt'],
                  templates: [entry],
                ),
                child: const Text('批量设置'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('批量设置'));
      await tester.pumpAndSettle();
      expect(find.text('新书默认：默认模板'), findsOneWidget);
      await tester.ensureVisible(find.text('预览并选择模板覆盖字段（3 项）'));
      await tester.tap(find.text('预览并选择模板覆盖字段（3 项）'));
      await tester.pumpAndSettle();
      final prompt = find.byKey(const ValueKey('import-template-field-prompt'));
      await tester.ensureVisible(prompt);
      expect(find.text('可见模板提示'), findsOneWidget);
      await tester.tap(prompt);
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(const ValueKey('import-batch-confirm')),
      );
      await tester.tap(find.byKey(const ValueKey('import-batch-confirm')));
      await tester.pumpAndSettle();
      expect(shared!.templateFields, {
        TemplateField.fontSize,
        TemplateField.analysisMode,
      });
      expect(shared!.overrideAi, false);
      expect(shared!.templateStamp, companionTemplateStamp(entry));
      final first = shared!.copyWith(
        templateName: '',
        resetTemplateFields: true,
      );
      ImportReviewSettings? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ImportSettingsEditor(
                initial: first,
                templates: [entry],
                onChanged: (value) => chosen = value,
              ),
            ),
          ),
        ),
      );
      expect(find.text('不套用模板'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('import-template-field-fontSize')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('import-template-choice')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('默认模板').last);
      await tester.pumpAndSettle();
      expect(chosen!.templateName, '默认模板');
      expect(chosen!.templateFields, isNull);
      expect(shared!.templateName, isNull);
      expect(shared!.templateFields, {
        TemplateField.fontSize,
        TemplateField.analysisMode,
      });
      expect(tester.takeException(), isNull);
    },
  );
}
