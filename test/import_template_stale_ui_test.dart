import 'package:bandu_reader/ai/templates.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/ui/import_ai_settings.dart';
import 'package:bandu_reader/ui/import_review_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final templateName in <String?>['已移除的批量模板', null]) {
    testWidgets(
      'a vanished ${templateName == null ? 'default' : 'named'} template preserves explicit mode and can be opted out',
      (tester) async {
        ImportReviewSettings? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ImportSettingsEditor(
                  initial: ImportReviewSettings(
                    templateName: templateName,
                    templateFields: {TemplateField.analysisMode},
                    analysisMode: 'none',
                  ),
                  templates: const [],
                  onChanged: (value) => result = value,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final ai = tester.widget<ImportAiSettingsEditor>(
          find.byType(ImportAiSettingsEditor),
        );
        expect(ai.settings.analysisMode, 'none');
        expect(ai.settings.overrideAi, false);
        expect(result, isNull);
        expect(
          find.text(templateName == null ? '新书默认（未设置）' : '原选择已移除，请重新选择'),
          findsOneWidget,
        );
        final template = find.byKey(const ValueKey('import-template-choice'));
        await Scrollable.ensureVisible(tester.element(template), alignment: .5);
        await tester.pumpAndSettle();
        expect(template.hitTestable(), findsOneWidget);
        await tester.tap(template);
        await tester.pumpAndSettle();
        await tester.tap(find.text('不套用模板').last);
        await tester.pumpAndSettle();
        expect(result!.templateName, '');
        expect(result!.templateFields, isNull);
        expect(result!.analysisMode, 'none');
        expect(result!.overrideAi, false);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
