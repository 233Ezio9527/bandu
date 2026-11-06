import 'dart:convert';

import 'package:drift/drift.dart';

import 'repository.dart';
import 'models.dart';
import 'template_preferences.dart';
import '../data/reader_store.dart';
import '../data/shelf_repository.dart';

import 'dart:io';

export 'template_preferences.dart';

/// Preferences are reusable. Credentials, API assignment and spoiler access
/// belong to the destination book and must never be widened by a template.
CompanionSettings applyCompanionPreferences(
  CompanionSettings target,
  CompanionSettings source,
) => CompanionSettings(
  profileId: target.profileId,
  fallbackProfileId: target.fallbackProfileId,
  taskRoutes: target.taskRoutes,
  quota: target.quota,
  strict: target.strict,
  historicalRead: target.historicalRead,
  recall: target.recall,
  intents: List.of(source.intents),
  prompt: source.prompt,
  length: source.length,
  tone: source.tone,
  extension: source.extension,
  ideaMode: source.ideaMode,
  taskPrompts: Map.of(source.taskPrompts),
);

class CompanionTemplateRepository {
  CompanionTemplateRepository(this.ai);
  final AiRepository ai;
  Future<List<CompanionTemplateEntry>> entries() async {
    final rows = await ai.store
        .customSelect(
          'SELECT name,config FROM companion_templates ORDER BY name LIMIT 101',
        )
        .get();
    if (rows.length > 100) throw StateError('最多100个模板');
    return [
      for (final row in rows)
        CompanionTemplateEntry.decode(
          row.read<String>('name'),
          row.read<String>('config'),
        ),
    ];
  }

  Future<Map<String, CompanionSettings>> list() async => {
    for (final entry in await entries())
      entry.name: entry.applyAi(const CompanionSettings(), entry.fields),
  };

  Future<CompanionTemplateEntry?> defaultEntry() async {
    final defaults = (await entries()).where((e) => e.isDefault).toList();
    if (defaults.length > 1) throw const FormatException('新书默认模板不唯一');
    return defaults.firstOrNull;
  }

  /// null means the new-book default, but updates inherit the previous source.
  /// Empty explicitly opts out; a name is an explicit independent selection.
  Future<CompanionTemplateEntry?> resolveForImport(
    String? choice, {
    required bool updating,
  }) async {
    if (choice == '') return null;
    if (choice == null) return updating ? null : defaultEntry();
    final selected = (await entries())
        .where((e) => e.name == choice)
        .firstOrNull;
    if (selected == null) throw StateError('所选模板已移除，请重新选择；文件尚未导入');
    return selected;
  }

  Future<void> assertCurrent(CompanionTemplateEntry entry) async {
    final current = (await entries())
        .where((value) => value.name == entry.name)
        .firstOrNull;
    if (current == null ||
        jsonEncode(current.toJson()) != jsonEncode(entry.toJson())) {
      throw StateError('模板在预览或导入期间发生变化，请重新预览');
    }
  }

  Future<CompanionTemplateEntry> capture(
    String name,
    int bookId,
    CompanionSettings value, {
    Set<TemplateField> fields = const {
      ...templateAiFields,
      ...templateReadingFields,
      TemplateField.analysisMode,
    },
  }) async {
    final shelf = ShelfRepository(ai.store, Directory.systemTemp);
    return CompanionTemplateEntry(
      name: name,
      ai: value,
      reading: await shelf.reading(bookId),
      fontSize: (await ai.store.readingState(bookId)).fontSize,
      analysisMode: (await ai.store.analysisOptions(bookId)).mode,
      fields: fields,
    );
  }

  Future<void> _font(
    CompanionTemplateEntry entry,
    Set<TemplateField> fields,
  ) async {
    if (!fields.contains(TemplateField.font) ||
        !entry.reading.font.startsWith('local:')) {
      return;
    }
    final row = await ai.store
        .customSelect(
          'SELECT id FROM local_fonts WHERE id=?',
          variables: [Variable(entry.reading.font)],
        )
        .getSingleOrNull();
    if (row == null) throw const FormatException('模板中的本地字体不可用，请重新选择字体');
  }

  Future<void> validateEntry(CompanionTemplateEntry entry) async {
    entry.validate();
    await _font(entry, entry.fields);
  }

  Future<void> saveEntry(CompanionTemplateEntry value) =>
      ai.store.transaction(() async {
        final entry = value.copyWith(name: value.name.trim());
        entry.validate();
        await _font(entry, entry.fields);
        final all = await entries();
        final previous = all.where((e) => e.name == entry.name).firstOrNull;
        if (all.length >= 100 && previous == null) throw StateError('最多100个模板');
        final saved = entry.copyWith(
          isDefault: entry.isDefault || previous?.isDefault == true,
        );
        if (saved.isDefault) {
          for (final other in all.where(
            (e) => e.isDefault && e.name != saved.name,
          )) {
            await _write(other.copyWith(isDefault: false));
          }
        }
        await _write(saved);
      });

  Future<void> _write(CompanionTemplateEntry entry) => ai.store.customStatement(
    'INSERT OR REPLACE INTO companion_templates VALUES(?,?)',
    [entry.name, jsonEncode(entry.toJson())],
  );

  Future<void> setDefault(String? name) => ai.store.transaction(() async {
    final all = await entries();
    if (name != null && !all.any((e) => e.name == name)) {
      throw StateError('模板已不存在');
    }
    for (final entry in all) {
      final selected = entry.name == name;
      if (entry.isDefault != selected) {
        await _write(entry.copyWith(isDefault: selected));
      }
    }
  });

  Future<void> save(String name, CompanionSettings settings) =>
      saveEntry(CompanionTemplateEntry(name: name, ai: settings));

  Future<void> delete(String name) => ai.store.customStatement(
    'DELETE FROM companion_templates WHERE name=?',
    [name],
  );

  Future<int> applyTo(
    List<int> books,
    CompanionTemplateEntry entry, {
    Set<TemplateField>? fields,
    bool Function()? canCommit,
  }) async {
    entry.validate();
    final selected = Set<TemplateField>.of(fields ?? entry.fields);
    entry.applyAi(const CompanionSettings(), selected);
    if (books.isEmpty ||
        books.toSet().length != books.length ||
        books.length > 20) {
      throw ArgumentError('每次选择1至20本不同的书');
    }
    void check() {
      if (canCommit?.call() == false) {
        throw const FormatException('书库状态已变化，未应用模板');
      }
    }

    return ai.store.transaction(() async {
      check();
      await _font(entry, selected);
      final shelf = ShelfRepository(ai.store, Directory.systemTemp);
      for (final id in books) {
        check();
        final row = await ai.store
            .customSelect(
              '''SELECT b.id,COALESCE(m.content_type,
          CASE WHEN b.kind='comic' THEN 'comic' ELSE 'novel' END) content_type
          FROM books b LEFT JOIN book_library m ON m.book_id=b.id
          LEFT JOIN book_versions v ON v.book_id=b.id
          LEFT JOIN book_families f ON f.id=v.family_id
          WHERE b.id=? AND COALESCE(m.trashed,0)=0
          AND (v.book_id IS NULL OR f.current_book_id=b.id)''',
              variables: [Variable(id)],
            )
            .getSingleOrNull();
        if (row == null) throw StateError('目标书籍已删除、变为旧版或在回收站，请重新选择');
        if (selected.any(templateAiFields.contains)) {
          final existing = await ai.store
              .customSelect(
                'SELECT config FROM companion_settings WHERE book_id=?',
                variables: [Variable(id)],
              )
              .getSingleOrNull();
          final awaitingDefault =
              existing == null ||
              (jsonDecode(existing.read<String>('config'))
                      as Map)['deferDefaultProfile'] ==
                  true;
          final target = await ai.settings(id);
          await ai.saveSettings(
            id,
            entry.applyAi(target, selected),
            deferDefaultProfile: target.profileId == null && awaitingDefault,
          );
        }
        check();
        if (selected.any((f) => f.isReading && f != TemplateField.fontSize)) {
          await shelf.saveReading(
            id,
            entry.applyReading(await shelf.reading(id), selected),
          );
        }
        check();
        if (selected.contains(TemplateField.fontSize)) {
          final target = await ai.store.readingState(id);
          await ai.store.saveReadingState(
            id,
            ReadingState(
              offset: target.offset,
              chapterOrdinal: target.chapterOrdinal,
              fontSize: entry.fontSize,
            ),
            recordRead: false,
          );
        }
        check();
        if (selected.contains(TemplateField.analysisMode)) {
          final target = await ai.store.analysisOptions(id);
          await ai.store.saveAnalysisOptions(
            id,
            row.read<String>('content_type') == 'novel'
                ? entry.analysisMode
                : 'none',
            target.focus,
          );
        }
        check();
      }
      return books.length;
    });
  }

  Future<int> copyTo(List<int> books, CompanionSettings preferences) =>
      applyTo(books, CompanionTemplateEntry(name: '当前伴读偏好', ai: preferences));
}
