// Diagnostic-only local admission fixture; never imported by lib/main.dart.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../ai/models.dart';
import '../analysis/as_read_planner.dart';
import '../core/read_scope.dart';
import '../data/reader_store.dart';
import '../ui/analysis_page.dart';

Future<void> runAsReadAdmissionProbe({
  required ReaderStore store,
  required Directory root,
  required Future<Element> Function(bool Function(Widget)) wait,
  required Future<void> Function(Duration) frames,
  required Future<void> Function(String) sample,
}) async {
  final menu = await wait(
    (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
  );
  (menu.widget as PopupMenuButton<String>).onSelected!('analysis');
  final page = await wait((w) => w is AnalysisPage);
  final controller = (page.widget as AnalysisPage).controller;
  final estimate = await controller.estimate(1);
  if (estimate.rawUnits != 20000000) {
    throw StateError('As-read pressure source differs');
  }
  final jobId = await controller.prepare(estimate, mode: 'asRead');
  final job = (await store.analysisJob(jobId))!;
  // Explicit diagnostic read evidence; the remaining book stays unread. Do not
  // start the controller or grant a transport permission in this fixture.
  await store.markRead(1, [const SourceRange(0, 3000)]);
  await sample('as-read-admission-prepared');
  final stopwatch = Stopwatch()..start();
  final ids = await AsReadPlanner(store).plan(
    job,
    const AnalysisReadingView(
      bookId: 1,
      position: 3000,
      visible: [],
      active: true,
      idle: true,
    ),
    const CompanionSettings(),
    cancelled: () => false,
  );
  stopwatch.stop();
  if (ids.isEmpty || ids.length > 64) {
    throw StateError('As-read admission batch is invalid');
  }
  await sample('as-read-admission-complete');
  await File('${root.path}/as-read-admission.json').writeAsString(
    jsonEncode({
      'synthetic': true,
      'realApiRequests': 0,
      'runPermissionGranted': false,
      'job': jobId,
      'preparedSegments': job.totalSegments,
      'canonicalSha256Utf8': estimate.canonicalSha256,
      'explicitSyntheticReadRange': [0, 3000],
      'admittedSegmentIds': ids,
      'maxBatch': 64,
      'plannerElapsedMsExcludingSamples': stopwatch.elapsedMilliseconds,
    }),
  );
  Navigator.of(page).pop();
  await frames(const Duration(milliseconds: 500));
  await sample('as-read-admission-reader-return');
}
