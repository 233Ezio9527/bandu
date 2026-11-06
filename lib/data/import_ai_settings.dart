import 'dart:convert';

import 'package:drift/drift.dart' show Variable;

import '../ai/models.dart';
import '../ai/repository.dart';
import 'import_review.dart';
import 'reader_store.dart';

/// Import choices never read keys, create jobs or reserve paid requests.
Future<void> validateImportAiSettings(
  ReaderStore store,
  ImportReviewSettings settings,
) async {
  settings.validate();
  if (settings.profileId == null) return;
  final profile = await store
      .customSelect(
        'SELECT id FROM api_profiles WHERE id=?',
        variables: [Variable(settings.profileId!)],
      )
      .getSingleOrNull();
  if (profile == null) throw StateError('所选 API 已移除，请重新选择；文件尚未导入');
}

Future<void> applyImportAiSettings(
  ReaderStore store,
  int bookId,
  ImportReviewSettings settings, {
  required bool updating,
  required String contentType,
}) async {
  if (contentType == 'comic' || updating && !settings.overrideAi) return;
  await validateImportAiSettings(store, settings);
  final ai = AiRepository(store);
  final old = await ai.settings(bookId);
  final pool = await ai.profiles();
  final defaultProfile =
      pool.where((profile) => profile.isDefault).firstOrNull ??
      pool.firstOrNull;
  // Choosing a unified profile replaces inherited advanced routing only when
  // the user explicitly applies these import choices to an updated source.
  final selected = settings.profileId ?? defaultProfile?.id;
  final config = old.toJson()..['profileId'] = selected;
  if (settings.overrideAi) {
    config['taskRoutes'] = <String, dynamic>{};
  }
  if (selected != null) {
    await ai.saveSettings(bookId, CompanionSettings.decode(jsonEncode(config)));
  }
  final options = await store.analysisOptions(bookId);
  await store.saveAnalysisOptions(
    bookId,
    contentType == 'novel' ? settings.analysisMode : 'none',
    options.focus,
  );
}
