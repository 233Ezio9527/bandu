import 'dart:async';
import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _DelayedProfileSnapshot extends AiRepository {
  _DelayedProfileSnapshot(super.store);
  final captured = Completer<void>();
  final release = Completer<void>();
  var _held = false;

  @override
  Future<List<ApiProfile>> profiles() async {
    final snapshot = await super.profiles();
    if (!_held) {
      _held = true;
      captured.complete();
      await release.future;
    }
    return snapshot;
  }
}

void main() {
  late ReaderStore store;
  late AiRepository writer;
  late int book;
  const defaultProfile = ApiProfile(
    id: 'default',
    name: '合成默认接口',
    baseUrl: 'https://default.invalid/v1',
    model: 'offline',
    isDefault: true,
  );
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    writer = AiRepository(store);
    book = await store.addBook('首次偏好竞态', '/synthetic-settings.txt');
  });
  tearDown(() => store.close());

  Future<void> checkConcurrentSave(
    CompanionSettings explicit, {
    required bool hasDefault,
  }) async {
    if (hasDefault) await writer.saveProfile(defaultProfile);
    final reader = _DelayedProfileSnapshot(store);
    final pending = reader.settings(book);
    await reader.captured.future;
    try {
      await writer.saveSettings(book, explicit);
    } finally {
      reader.release.complete();
    }
    expect(
      (await pending).toJson(),
      explicit.toJson(),
      reason:
          'A completed explicit save wins over a stale initial default lookup',
    );
    expect((await writer.settings(book)).toJson(), explicit.toJson());
    final raw =
        (await store
                .customSelect(
                  'SELECT config FROM companion_settings WHERE book_id=?',
                  variables: [Variable(book)],
                )
                .getSingle())
            .read<String>('config');
    expect(jsonDecode(raw), explicit.toJson());
    expect(
      await store.customSelect('SELECT 1 FROM ai_explanations').get(),
      isEmpty,
    );
    expect(
      await store.customSelect('SELECT 1 FROM ai_usage_attempts').get(),
      isEmpty,
    );
  }

  test('initial default lookup preserves a completed explicit profile and all preferences', () async {
    await checkConcurrentSave(
      const CompanionSettings(
        profileId: 'explicit-choice',
        fallbackProfileId: 'explicit-backup',
        strict: false,
        historicalRead: true,
        recall: false,
        prompt: '明确保存的偏好',
        tone: '简洁准确',
        ideaMode: '质疑检查',
      ),
      hasDefault: true,
    );
  });

  test(
    'initial default lookup preserves an explicit unbound paused preference',
    () async {
      await checkConcurrentSave(
        const CompanionSettings(
          prompt: '明确不绑定接口',
          strict: false,
          recall: false,
        ),
        hasDefault: true,
      );
    },
  );

  test('empty initial profile snapshot still returns concurrently saved preferences', () async {
    await checkConcurrentSave(
      const CompanionSettings(prompt: '先写本书偏好', historicalRead: true),
      hasDefault: false,
    );
  });

  test('an untouched book without profiles stays eligible for its future first default', () async {
    expect((await writer.settings(book)).profileId, isNull);
    expect(
      await store.customSelect('SELECT 1 FROM companion_settings').get(),
      isEmpty,
    );
    await writer.saveProfile(defaultProfile);
    expect((await writer.settings(book)).profileId, defaultProfile.id);
  });
}
