import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/data/content_removal_schema.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/report_access_fixture.dart';

void main() {
  late ReaderStore store;
  late Map<String, int> identities;
  late int book;

  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    final fixture = await seedReportAccessFixture(store);
    book = fixture.book;
    final explanation = await fixture.repository.create(
      fixture.source,
      (await fixture.repository.profiles()).single,
      const CompanionSettings(),
    );
    await fixture.repository.save(
      explanation.update(content: '原解释正文', status: 'complete'),
    );
    final notes = IdeaRepository(store);
    final run = await notes.createRun(
      bookId: book,
      kind: 'summary',
      question: '',
      snapshot: '{}',
      settings: '{}',
      model: 'synthetic',
    );
    await notes.output(run.id, '原讨论正文', 'complete', '', null);
    final output =
        (await store
                .customSelect(
                  'SELECT id FROM analysis_outputs ORDER BY id DESC LIMIT 1',
                )
                .getSingle())
            .read<int>('id');
    final report = await store.customInsert(
      "INSERT INTO reports(book_id,revision,dependency,settings_json,focus,status,created,updated) VALUES(?,0,'fixture','{}','','paused','now','now')",
      variables: [Variable(book)],
    );
    final node = await store.customInsert(
      "INSERT INTO report_nodes(report_id,level,ordinal,status) VALUES(?,0,0,'failed')",
      variables: [Variable(report)],
    );
    final version = await store.customInsert(
      "INSERT INTO report_versions(node_id,status,content,parsed_json,profile_json,created,updated) VALUES(?,'complete','原报告正文','{\"brief\":\"原摘要\"}','{}','now','now')",
      variables: [Variable(node)],
    );
    identities = {
      'explanation': explanation.id,
      'idea_run': run.id,
      'analysis_output': output,
      'report_version': version,
    };
    for (final entry in identities.entries) {
      final shape = generatedRemovalShapes[entry.key]!;
      if (entry.key == 'analysis_output') {
        await store.removeAnalysisOutputIndex(entry.value);
        await store.customStatement(
          'DELETE FROM analysis_facts WHERE output_id=?',
          [entry.value],
        );
      }
      await store.customStatement(
        "UPDATE ${shape.table} SET ${shape.payload.keys.map((column) => '$column=?').join(',')},status='paused' WHERE id=?",
        [...shape.payload.values, entry.value],
      );
      await store.customStatement(
        'INSERT INTO removed_generated(kind,row_id,book_id,preview_sha256,payload_bytes,removed) VALUES(?,?,?,?,?,?)',
        [entry.key, entry.value, book, 'a' * 64, 17, '2026-10-23T00:00:00Z'],
      );
    }
  });
  tearDown(() => store.close());

  Future<void> replace(
    String table,
    Map<String, Object?> row,
  ) => store.customStatement(
    'INSERT OR REPLACE INTO $table (${row.keys.join(',')}) VALUES (${List.filled(row.length, '?').join(',')})',
    row.values.toList(),
  );

  for (final kind in generatedRemovalKinds) {
    test(
      '$kind rejects replacement before losing its cleared identity with recursive triggers on or off',
      () async {
        final shape = generatedRemovalShapes[kind]!;
        final id = identities[kind]!;
        final original =
            (await store
                    .customSelect(
                      'SELECT * FROM ${shape.table} WHERE id=?',
                      variables: [Variable(id)],
                    )
                    .getSingle())
                .data;
        final marker =
            (await store
                    .customSelect(
                      'SELECT * FROM removed_generated WHERE kind=? AND row_id=?',
                      variables: [Variable(kind), Variable(id)],
                    )
                    .getSingle())
                .data;
        for (final recursive in [false, true]) {
          await store.customStatement(
            'PRAGMA recursive_triggers=${recursive ? 'ON' : 'OFF'}',
          );
          final restored = <String, Object?>{
            ...original,
            'status': 'complete',
            for (final column in shape.payload.keys)
              column: column == 'parsed_json' ? '{"brief":"迟到正文"}' : '迟到正文',
          };
          // The empty replacement is also forbidden: REPLACE must never erase
          // the marker through its implicit delete and silently reset identity.
          for (final replacement in [restored, original]) {
            await expectLater(
              replace(shape.table, replacement),
              throwsA(
                predicate<Object>(
                  (error) => error.toString().contains('已清理的成果不能被替换写入恢复'),
                ),
              ),
            );
            final kept = await store
                .customSelect(
                  'SELECT * FROM ${shape.table} WHERE id=?',
                  variables: [Variable(id)],
                )
                .getSingle();
            expect(kept.data, original);
            final keptMarker = await store
                .customSelect(
                  'SELECT * FROM removed_generated WHERE kind=? AND row_id=?',
                  variables: [Variable(kind), Variable(id)],
                )
                .getSingle();
            expect(keptMarker.data, marker);
            expect(await store.generatedRemoved(kind, id), true);
          }
        }

        final newId = id + 1000000;
        final fresh = <String, Object?>{
          ...original,
          'id': newId,
          'status': 'complete',
          for (final column in shape.payload.keys)
            column: column == 'parsed_json' ? '{"brief":"新任务正文"}' : '新任务正文',
        };
        await replace(shape.table, fresh);
        final created = await store
            .customSelect(
              'SELECT * FROM ${shape.table} WHERE id=?',
              variables: [Variable(newId)],
            )
            .getSingle();
        expect(created.read<String>('content'), '新任务正文');
        expect(await store.generatedRemoved(kind, newId), false);
        expect(await store.generatedRemoved(kind, id), true);
        expect(
          await store.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
        expect((await store.usageTotals()).attempts, 0);
      },
    );
  }
}
