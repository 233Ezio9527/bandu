"""Prepare a fresh synthetic selective restore workload before app launch; never reuse run evidence."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


parser = argparse.ArgumentParser()
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--synthetic-source', type=Path, required=True)
args = parser.parse_args()
root, seed = args.output.resolve(), args.synthetic_source.resolve()
owner = Path('D:/codex-toolchains/benchmarks').resolve()
assert root.parent == owner and root.name.startswith('bandu-full-v058-restore-')
assert root.drive.upper() == 'D:' and owner.drive.upper() == 'D:'
assert not root.exists(), 'A fresh owned output is required; no overwrites'
assert seed.drive.upper() == 'D:' and seed.name == 'bandu-navigation-v016-a2b5f954'
report = json.loads((seed / 'report.json').read_text(encoding='utf-8'))
assert report['verified'] is True and report['units'] == 20000000 and report['realRequests'] == 0
source = seed / 'originals/navigation-20m.txt'
expected_sha = '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
assert source.stat().st_size == 56800000 and digest(source) == expected_sha
seed_database = seed / 'reader.sqlite'
seed_database_sha = digest(seed_database)
root.mkdir()
(root / 'originals').mkdir()
original = root / 'originals/probe.txt'
shutil.copyfile(source, original)
assert digest(original) == expected_sha
profile = {
    'id': 'cleanup056', 'name': '离线清理验证',
    'baseUrl': 'https://example.invalid', 'model': 'synthetic',
    'isDefault': True, 'timeoutSeconds': 90, 'retries': 0,
    'maxTokens': 2048, 'requestUsage': False,
}
encoded_profile = json.dumps(profile, ensure_ascii=False, separators=(',', ':'))
settings = json.dumps({
    'profileId': 'cleanup056', 'fallbackProfileId': None, 'strict': True,
    'intents': ['理解情节'], 'prompt': '', 'length': '适中', 'tone': '轻松朋友',
    'extension': '适当补充', 'historicalRead': False, 'recall': True,
    'taskRoutes': {}, 'quota': {'mode': 'unlimited', 'limit': 0, 'afterAttemptId': 0},
    'ideaMode': '讨论完善', 'taskPrompts': {},
}, ensure_ascii=False, separators=(',', ':'))
sizes = []
with closing(sqlite3.connect(seed_database.as_uri() + '?mode=ro', uri=True)) as old, closing(sqlite3.connect(root / 'reader.sqlite')) as db:
    assert old.execute('PRAGMA user_version').fetchone() == (12,)
    assert old.execute('SELECT id,units FROM books').fetchall() == [(1, 20000000)]
    old.backup(db)
    tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    # This copied database is an explicitly synthetic legacy fixture. Foreign
    # keys are disabled only while removing its old test-generated records.
    db.execute('PRAGMA foreign_keys=OFF')
    for table in ['idea_runs', 'idea_tags', 'idea_revisions', 'ideas', 'idea_drafts',
                  'ai_drafts', 'ai_explanations', 'api_profiles', 'companion_settings',
                  'chapter_undo', 'chapter_undo_meta', 'reading_visits', 'read_ranges',
                  'quotes', 'reading_marks']:
        if table in tables:
            db.execute('DELETE FROM ' + table)
    db.execute('UPDATE books SET title=?,path=? WHERE id=1', ('两千万字符选择性恢复验证', str(original)))
    db.execute('DELETE FROM chapters WHERE book_id=1')
    db.execute('INSERT INTO chapters VALUES(1,0,?,?,0,20000000)', ('合成单章', ''))
    db.execute('UPDATE reading_state SET source_offset=0,font_size=22,chapter_ordinal=0 WHERE book_id=1')
    db.execute('UPDATE book_library SET trashed=0,sort_key=0 WHERE book_id=1')
    db.execute('INSERT OR REPLACE INTO reading_options VALUES(1,?)',
               (json.dumps({'experience': {'autoEnabled': False}, 'textFilters': []}),))
    db.execute('INSERT INTO api_profiles VALUES(?,?)', ('cleanup056', encoded_profile))
    db.execute('INSERT INTO companion_settings VALUES(1,?)', (settings,))
    first = db.execute('SELECT body FROM blocks WHERE book_id=1 ORDER BY ordinal LIMIT 1').fetchone()[0][:8]
    units = len(first.encode('utf-16-le')) // 2
    assert first and units <= 16
    # Python allocates one bounded payload at a time. No giant strings are
    # generated in the measured application process; the largest row is first
    # in cleanup's DESC metadata page and must never be fetched by that page.
    for identity in range(1, 1001):
        size = 3500000 if identity == 1000 else 64000
        prefix = f'SYNTHETIC-RESULT-{identity}\n'
        body = prefix + 'x' * (size - len(prefix))
        db.execute('''INSERT INTO ai_explanations
            (id,book_id,start,end,source,profile,settings,created,parent_id,content,status,error,usage,attempts,topic_id,reply_to,question,context)
            VALUES(?,1,0,?,?,?,?,?,NULL,?,'complete','',NULL,1,?,NULL,'','{}')''',
            (identity, units, first, encoded_profile, settings, '2026-10-23T00:00:00Z', body, identity))
        sizes.append(size)
    del body
    for identity in range(1, 21):
        origin = 1001 - identity
        db.execute('INSERT INTO ideas(id,book_id,body,tags,created,explanation_id,excerpt) VALUES(?,1,?,?,?,?,?)',
                   (identity, f'合成个人点子 {identity} 保留', '[]', '2026-10-23T00:00:00Z', origin, f'SYNTHETIC-RESULT-{origin}'))
    db.execute('INSERT INTO idea_drafts VALUES(?,?)', ('new:1:0', '保留的合成点子草稿'))
    db.execute('INSERT INTO ai_drafts VALUES(?,?)', (1000, '保留的合成追问草稿'))
    db.execute('INSERT INTO quotes(book_id,start,end,body) VALUES(1,0,?,?)', (units, first))
    db.execute('INSERT INTO read_ranges VALUES(1,0,?)', (units,))
    db.commit()
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert db.execute('SELECT count(*),sum(length(CAST(content AS BLOB))),max(length(CAST(content AS BLOB))) FROM ai_explanations').fetchone() == (1000, sum(sizes), 3500000)
    assert db.execute('SELECT count(*) FROM ideas').fetchone() == (20,)
    assert db.execute('SELECT count(*),sum(length(CAST(body AS BLOB))) FROM blocks').fetchone() == (4908, 56800000)
assert digest(seed_database) == seed_database_sha, 'The trusted source database must stay read-only'
marker = {
    'synthetic': True, 'schema': 12, 'books': 1, 'largeBookUnits': 20000000,
    'realRequests': 0, 'cycles': 4, 'selectiveRestoreOnly': True,
    'generatedRecords': 1000, 'generatedPayloadBytes': sum(sizes),
    'largestGeneratedBytes': 3500000, 'largestGeneratedId': 1000,
    'notes': 20, 'sourceSha256': expected_sha, 'sourceBytes': 56800000,
    'sourceFixture': str(seed), 'sourceDatabaseSha256': seed_database_sha,
    'preparedDatabaseSha256': digest(root / 'reader.sqlite'),
    'payloadConstructionBeforeAppLaunch': True, 'fixture': str(root),
}
(root / 'memory-probe-input.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
(root / 'original-before.json').write_text(json.dumps({'sha256': expected_sha, 'bytes': 56800000}), encoding='utf-8')
print(json.dumps({'verified': True, 'root': str(root), 'units': 20000000,
                  'generatedRecords': 1000, 'generatedPayloadBytes': sum(sizes),
                  'sourceSha256': expected_sha}))

