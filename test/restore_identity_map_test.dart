import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/restore_identity_map.dart';
import 'package:bandu_reader/data/restore_row_schema.dart';
import 'package:flutter_test/flutter_test.dart';

final _maps = RestoreIdentityMaps(
  ids: {
    for (final domain in {
      ...RestoreRowCodec.supportedTables,
      'usage_calls',
      'usage_cursors',
      'reading_sessions',
      'usage_positions',
    })
      domain: {
        for (var id = 1; id <= 20; id++) id: id + 100,
        'p': 'restored_p',
        'q': 'restored_q',
        '组': '组_副本',
        'call': 'restored_call',
        'session': 'restored_session',
        'local:abc': 'local:abc',
      },
  },
  paths: {
    '/incoming/originals/1.epub': '/staged/originals/101.epub',
    '1-4.png': '101-4.png',
  },
);

Map<String, dynamic> _attachment(int book, int explanation) => {
  'key': '00000000000000000000000000000001',
  'kind': 'ai',
  'book': book,
  'explanation': explanation,
  'start': 7,
  'end': 12,
  'text': '用户文字中的 #1、book:2 都不能替换',
  'sourceHash': 'a' * 64,
};

Map<String, dynamic> _settings() => {
  'profileId': 'p',
  'fallbackProfileId': 'q',
  'taskRoutes': {
    'ideaSummary': {'profileId': 'q', 'model': 'm1'},
  },
  'quota': {'tokens': 1, 'id': 2},
  'prompt': 'id=1',
};

Map<String, dynamic> _json(Map<String, Object?> row, String key) =>
    jsonDecode(row[key] as String) as Map<String, dynamic>;

void main() {
  test(
    'every canonical schema table and SQL identity FK has a codec',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bandu-restore-codec-',
      );
      final store = ReaderStore(File('${root.path}/reader.sqlite'));
      try {
        final tables = await store
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
            )
            .get();
        for (final tableRow in tables) {
          final table = tableRow.read<String>('name');
          expect(
            RestoreRowCodec.supportedTables.contains(table) ||
                RestoreRowCodec.excludedTables.contains(table),
            isTrue,
            reason: table,
          );
          if (!RestoreRowCodec.supportedTables.contains(table)) continue;
          final foreignKeys = await store
              .customSelect('PRAGMA foreign_key_list($table)')
              .get();
          for (final fk in foreignKeys) {
            final column = fk.read<String>('from');
            if (table == 'epub_navigation' && column == 'parent') continue;
            expect(
              restoreSqlReferences[table]![column],
              column == 'book_id' ? 'books' : fk.read<String>('table'),
              reason: '$table.$column',
            );
          }
        }
      } finally {
        await store.close();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'all SQL identity columns map without rewriting ordinal coordinates',
    () {
      for (final entry in restoreSqlReferences.entries) {
        if (entry.key == 'idea_drafts') continue;
        final row = <String, Object?>{
          'ordinal': 1,
          'start': 1,
          'end': 12,
          for (final column in entry.value.keys)
            column: column == 'group_name'
                ? '组'
                : column == 'profile_id'
                ? 'p'
                : 1,
          for (final column
              in RestoreRowCodec.primaryIdentityColumns[entry.key] ??
                  const <String>[])
            column: 2,
          if (entry.key == 'removed_generated') ...{
            'kind': 'explanation',
            'row_id': 3,
          },
        };
        final rewritten = RestoreRowCodec.rewrite(entry.key, row, _maps);
        for (final column in entry.value.keys) {
          expect(
            rewritten[column],
            column == 'group_name'
                ? '组_副本'
                : column == 'profile_id'
                ? 'restored_p'
                : 101,
            reason: '${entry.key}.$column',
          );
        }
        expect(rewritten['ordinal'], 1, reason: entry.key);
        expect(rewritten['start'], 1, reason: entry.key);
        expect(rewritten['end'], 12, reason: entry.key);
      }
    },
  );

  test(
    'AI branches, recall proofs and materials retain coordinate identity',
    () {
      final original = <String, Object?>{
        'id': 1,
        'book_id': 2,
        'parent_id': 3,
        'reply_to': 4,
        'topic_id': 5,
        'profile': jsonEncode({'id': 'p', 'model': 'id=1'}),
        'settings': jsonEncode(_settings()),
        'context': jsonEncode({
          'ids': [6, 7],
          'recallSources': [
            {'b': 2, 'a': 1, 'z': 12, 't': '用户原文'},
          ],
          'materials': [
            {
              'id': 8,
              'ref': 0,
              'h': [
                [1, 2],
              ],
              'facts': [
                {'id': 9},
              ],
            },
          ],
        }),
      };
      final result = RestoreRowCodec.rewrite(
        'ai_explanations',
        original,
        _maps,
      );
      expect(result['id'], 101);
      expect(result['topic_id'], 105);
      expect(_json(result, 'profile')['id'], 'restored_p');
      final settings = _json(result, 'settings');
      expect(settings['profileId'], 'restored_p');
      expect(settings['fallbackProfileId'], 'restored_q');
      expect(settings['taskRoutes']['ideaSummary']['profileId'], 'restored_q');
      expect(settings['quota'], {'tokens': 1, 'id': 2});
      final context = _json(result, 'context');
      expect(context['ids'], [106, 107]);
      expect(context['recallSources'][0], {
        'b': 102,
        'a': 1,
        'z': 12,
        't': '用户原文',
      });
      expect(context['materials'][0], {
        'id': 108,
        'ref': 0,
        'h': [
          [1, 2],
        ],
        'facts': [
          {'id': 9},
        ],
      });
      expect(_json(original, 'context')['ids'], [6, 7]);
      final refs = RestoreRowCodec.references('ai_explanations', original);
      expect(refs, contains(const RestoreReference('analysis_outputs', 8)));
      expect(
        refs,
        isNot(contains(const RestoreReference('ai_explanations', 1))),
      );
    },
  );

  test('cross-book snapshots map frozen notes, source settings and edits', () {
    final source = <String, Object?>{
      'id': 1,
      'book_id': 2,
      'idea_id': null,
      'parent_id': 3,
      'settings': jsonEncode(_settings()),
      'snapshot': jsonEncode({
        'crossBook': true,
        'ids': [4, 5],
        'context': [3],
        'notes': [
          {
            'id': 4,
            'book': 2,
            'explanation': 6,
            'attachments': [_attachment(2, 6)],
          },
          {'id': 5, 'book': 7, 'explanation': null},
        ],
        'sourceBooks': [
          {'book': 2, 'settings': _settings(), 'filterVersion': '1'},
          {'book': 7, 'settings': _settings(), 'filterVersion': '2'},
        ],
        'summaryEdit': {'id': 8, 'run': 3, 'body': '#1 stays'},
      }),
    };
    final result = RestoreRowCodec.rewrite('idea_runs', source, _maps);
    final snapshot = _json(result, 'snapshot');
    expect(snapshot['ids'], [104, 105]);
    expect(snapshot['context'], [103]);
    expect(snapshot['notes'][0]['book'], 102);
    expect(snapshot['notes'][0]['id'], 104);
    expect(snapshot['notes'][0]['explanation'], 106);
    expect(snapshot['notes'][0]['attachments'][0]['book'], 102);
    expect(snapshot['notes'][0]['attachments'][0]['start'], 7);
    expect(snapshot['sourceBooks'][1]['book'], 107);
    expect(snapshot['sourceBooks'][1]['settings']['profileId'], 'restored_p');
    expect(snapshot['summaryEdit'], {
      'id': 108,
      'run': 103,
      'body': '#1 stays',
    });
    expect(
      RestoreRowCodec.references('idea_runs', source),
      contains(const RestoreReference('books', 7)),
    );
    expect(RestoreRowCodec.ownershipReferences('idea_runs', source), {
      const RestoreReference('books', 2),
    });
  });

  test('revision and composition draft contexts share the same codec', () {
    final context = {
      'explanation': 2,
      'excerpt': '用户摘录',
      'attachments': [_attachment(1, 2)],
    };
    final result = RestoreRowCodec.rewrite('idea_revisions', {
      'id': 3,
      'idea_id': 4,
      'context': jsonEncode(context),
    }, _maps);
    expect(_json(result, 'context')['explanation'], 102);
    expect(_json(result, 'context')['attachments'][0]['book'], 101);
    final draft = RestoreRowCodec.rewrite('idea_drafts', {
      'name': 'new:1:2',
      'body': jsonEncode({'body': '不改 #2', 'context': context}),
    }, _maps);
    expect(draft['name'], 'new:101:102');
    expect(_json(draft, 'body')['context']['explanation'], 102);
    expect(_json(draft, 'body')['body'], '不改 #2');
    expect(
      RestoreRowCodec.ownershipReferences('idea_drafts', {'name': 'new:1:2'}),
      {const RestoreReference('books', 1)},
    );
  });

  test('typed edit draft owns only its note and remaps context while preserving its baseline and personal text', () {
    final original = {
      'format': 'bandu-idea-edit-v1',
      'baseCreated': '2026-01-01T01:02:03',
      'baseUpdated': '2026-01-02T04:05:06',
      'title': 'title id=2',
      'body': '{"book":1,"explanation":2}',
      'rawTags': '#1,2',
      'context': {
        'explanation': 2,
        'excerpt': '用户文字 book:1',
        'attachments': [_attachment(1, 2)],
      },
    };
    final source = <String, Object?>{
      'name': 'edit:4',
      'body': jsonEncode(original),
    };
    expect(RestoreRowCodec.ownershipReferences('idea_drafts', source), {
      const RestoreReference('ideas', 4),
    });
    expect(RestoreRowCodec.references('idea_drafts', source), {
      const RestoreReference('ideas', 4),
      const RestoreReference('books', 1),
      const RestoreReference('ai_explanations', 2),
    });
    final rewritten = RestoreRowCodec.rewrite('idea_drafts', source, _maps);
    expect(rewritten['name'], 'edit:104');
    expect(_json(rewritten, 'body'), {
      ...original,
      'context': {
        'explanation': 102,
        'excerpt': '用户文字 book:1',
        'attachments': [
          {..._attachment(1, 2), 'book': 101, 'explanation': 102},
        ],
      },
    });
    for (final malformed in [
      'not JSON',
      '[]',
      '{"format":"unknown","context":{}}',
    ]) {
      expect(
        () => RestoreRowCodec.rewrite('idea_drafts', {
          'name': 'edit:4',
          'body': malformed,
        }, _maps),
        throwsA(isA<FormatException>()),
      );
    }
  });

  for (final name in ['summary:1', 'reply:1']) {
    test('$name preserves selected branch and manual edit in drafts', () {
      final result = RestoreRowCodec.rewrite('idea_drafts', {
        'name': name,
        'body': jsonEncode({
          'format': 'bandu-summary-reply-v1',
          'text': '原样 #3',
          'parent': 2,
          'edit': 3,
        }),
      }, _maps);
      expect(result['name'], name.replaceFirst(':1', ':101'));
      expect(_json(result, 'body'), {
        'format': 'bandu-summary-reply-v1',
        'text': '原样 #3',
        'parent': 102,
        'edit': 103,
      });
    });
  }

  test('plain drafts and manual edit bodies remain opaque', () {
    for (final name in ['new:1:0', 'reply:1', 'summary:1', 'summary-edit:1']) {
      const body = '{"id":2,"parent":3,"text":"用户自己写的JSON"}';
      final result = RestoreRowCodec.rewrite('idea_drafts', {
        'name': name,
        'body': body,
      }, _maps);
      expect(result['body'], body);
    }
    expect(
      RestoreRowCodec.rewrite('idea_drafts', {
        'name': 'new:1:0',
        'body': '草稿',
      }, _maps)['name'],
      'new:101:0',
    );
  });

  test('analysis proofs/estimates, ledger grouping and report cutoff map explicitly', () {
    final job = RestoreRowCodec.rewrite('analysis_jobs', {
      'id': 1,
      'book_id': 2,
      'source_json': '{"dependency":"1","filterVersion":"2"}',
      'estimate_json': jsonEncode({
        'bookId': 2,
        'profileId': 'p',
        'input': {'low': 1, 'high': 2},
      }),
    }, _maps);
    expect(_json(job, 'estimate_json')['bookId'], 102);
    expect(job['source_json'], '{"dependency":"1","filterVersion":"2"}');
    final output = RestoreRowCodec.rewrite('analysis_outputs', {
      'id': 1,
      'segment_id': 2,
      'reused_from': 3,
      'source_json': jsonEncode({
        'bookId': 4,
        'start': 1,
        'end': 5,
        'hidden': [
          [1, 2],
        ],
        'text': '原文',
      }),
      'profile_json': '{"id":"p"}',
      'settings_json': '{"focus":"id:1"}',
    }, _maps);
    expect(_json(output, 'source_json')['bookId'], 104);
    expect(_json(output, 'source_json')['hidden'], [
      [1, 2],
    ]);
    expect(output['reused_from'], 103);
    final ledger = RestoreRowCodec.rewrite('ai_usage_attempts', {
      'id': 1,
      'book_id': 2,
      'call_id': 'call',
      'attempt': 1,
      'reported_total': 2,
      'profile_id': 'p',
    }, _maps);
    expect(ledger['call_id'], 'restored_call');
    expect(ledger['attempt'], 1);
    expect(ledger['reported_total'], 2);
    final report = RestoreRowCodec.rewrite('reports', {
      'id': 1,
      'book_id': 2,
      'after_usage': 3,
    }, _maps);
    expect(report['after_usage'], 103);
    expect(
      RestoreRowCodec.references('reports', {
        'id': 1,
        'book_id': 2,
        'after_usage': 3,
      }),
      {const RestoreReference('books', 2)},
    );
  });

  test(
    'EPUB ordinals and fragment paths stay local to remapped books/documents',
    () {
      final navigation = RestoreRowCodec.rewrite('epub_navigation', {
        'book_id': 1,
        'ordinal': 2,
        'parent': 1,
        'document_id': 3,
        'fragment': '#id1',
      }, _maps);
      expect(navigation, {
        'book_id': 101,
        'ordinal': 2,
        'parent': 1,
        'document_id': 103,
        'fragment': '#id1',
      });
      final chapters = RestoreRowCodec.rewrite('epub_chapter_documents', {
        'book_id': 1,
        'chapter_ordinal': 2,
        'document': 'OPS/1.xhtml',
      }, _maps);
      expect(chapters['document'], 'OPS/1.xhtml');
      expect(chapters['chapter_ordinal'], 2);
    },
  );

  test(
    'removed source markers and every generated marker follow exact domains',
    () {
      for (final kind in [
        'explanation',
        'idea_run',
        'analysis_output',
        'report_version',
      ]) {
        final result = RestoreRowCodec.rewrite('removed_generated', {
          'kind': kind,
          'row_id': 1,
          'book_id': 2,
          'payload_bytes': 1,
          'preview_sha256': 'a' * 64,
        }, _maps);
        expect(result['row_id'], 101);
        expect(result['book_id'], 102);
        expect(result['payload_bytes'], 1);
        expect(result['preview_sha256'], 'a' * 64);
      }
      final source = RestoreRowCodec.rewrite('removed_sources', {
        'book_id': 1,
        'bytes': 1,
        'units': 2,
        'blocks': 3,
      }, _maps);
      expect(source, {'book_id': 101, 'bytes': 1, 'units': 2, 'blocks': 3});
    },
  );

  test(
    'managed originals/cover/PDF/undo paths must have reviewed destinations',
    () {
      for (final table in ['books', 'pdf_documents', 'chapter_undo_meta']) {
        final column = table == 'books' ? 'path' : 'source_path';
        final result = RestoreRowCodec.rewrite(table, {
          if (table == 'books') 'id': 1 else 'book_id': 1,
          column: '/incoming/originals/1.epub',
        }, _maps);
        expect(result[column], '/staged/originals/101.epub');
        expect(
          () => RestoreRowCodec.rewrite(table, {
            column: '/unexpected.txt',
          }, _maps),
          throwsFormatException,
        );
      }
      expect(
        RestoreRowCodec.rewrite('book_library', {
          'book_id': 1,
          'cover': '1-4.png',
        }, _maps)['cover'],
        '101-4.png',
      );
    },
  );

  test(
    'unrecognized identity domains, invalid IDs and unknown drafts fail closed',
    () {
      expect(
        () => RestoreRowCodec.rewrite('unknown_future_table', {}, _maps),
        throwsFormatException,
      );
      expect(
        () => RestoreRowCodec.rewrite('file_cleanup', {
          'name': '/active/user/file',
        }, _maps),
        throwsFormatException,
      );
      expect(
        () =>
            RestoreRowCodec.rewrite('ideas', {'id': 999, 'book_id': 1}, _maps),
        throwsFormatException,
      );
      expect(
        () => RestoreRowCodec.references('ideas', {'book_id': -1}),
        throwsFormatException,
      );
      expect(
        () => RestoreRowCodec.rewrite('idea_drafts', {
          'name': 'future:1',
          'body': '原文',
        }, _maps),
        throwsFormatException,
      );
      expect(
        () => RestoreRowCodec.rewrite('removed_generated', {
          'kind': 'unknown',
          'book_id': 1,
          'row_id': 1,
        }, _maps),
        throwsFormatException,
      );
    },
  );
}
