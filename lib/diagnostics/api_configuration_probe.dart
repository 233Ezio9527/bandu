// Generated-library diagnostics only; normal entry never imports this file.
import 'disposal_wait.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ai/model_list.dart';
import '../ai/task_prompts.dart';
import '../ui/model_picker_page.dart';
import '../ui/task_prompts_page.dart';
import '../ui/continuous_reader.dart';

Future<void> runApiConfigurationProbe({
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  const cycles = 4;
  var closedPages = 0;
  for (var cycle = 0; cycle < cycles; cycle++) {
    final reader = await wait((w) => w is ContinuousReader);
    final navigator = Navigator.of(reader);
    final promptResult = navigator.push<Object?>(
      MaterialPageRoute(
        builder: (_) => TaskPromptsPage(
          commonPrompt: '共' * 4000,
          value: {for (final task in promptableAiTasks) task: '偏' * 4000},
        ),
      ),
    );
    final page = await wait((w) => w is TaskPromptsPage);
    await frames(const Duration(milliseconds: 350));
    await sample('api-prompts-open-$cycle');
    Navigator.of(page).pop();
    await promptResult;
    await frames(const Duration(milliseconds: 400));
    final modelResult = navigator.push<String>(
      MaterialPageRoute(
        builder: (_) => ModelPickerPage(
          models: List.generate(
            1000,
            (n) => AvailableModel(
              'synthetic-$n',
              name: '生成的模型 $n',
              owner: 'offline',
            ),
          ),
        ),
      ),
    );
    final picker = await wait((w) => w is ModelPickerPage);
    await frames(const Duration(milliseconds: 350));
    await sample('api-models-open-$cycle');
    Navigator.of(picker).pop();
    await modelResult;
    await frames(const Duration(milliseconds: 400));
    await wait((w) => w is ContinuousReader);
    // Inspect the active navigator tree after reverse transitions completed.
    var remaining = 0;
    void visit(Element element) {
      if (element.widget is TaskPromptsPage ||
          element.widget is ModelPickerPage) {
        remaining++;
      }
      element.visitChildren(visit);
    }

    await waitForDiagnosticDisposal(
      root: navigator.context as Element,
      matches: (w) => w is TaskPromptsPage || w is ModelPickerPage,
      frames: frames,
    );
    visit(navigator.context as Element);
    if (remaining != 0) throw StateError('Configuration pages remain mounted');
    closedPages++;
    await sample('api-config-closed-$cycle');
  }
  await File('${root.path}/api-configuration-probe.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'cycles': cycles,
      'closedCycles': closedPages,
      'mountedPagesAfterClose': 0,
      'taskPromptCount': promptableAiTasks.length,
      'unitsPerPrompt': 4000,
      'commonPromptUnits': 4000,
      'modelsPerCycle': 1000,
      'automaticGarbageCollectionRequested': false,
    }),
  );
}
