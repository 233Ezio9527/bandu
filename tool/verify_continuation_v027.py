"""Independently inspect only the owned native 0.27 fixture and its ledger."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('continuation-v027-')
evidence = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
assert evidence['verified'] and evidence['schema'] == 18 and evidence['realApiCalls'] == 0
assert evidence['reportedMockTokens'] == 69 and evidence['longAnswerReachedFinalHeading'] == 79
assert not (root / 'error.txt').exists()
with sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (18,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    book, path, units = db.execute('SELECT id,path,units FROM books').fetchone()
    original = root / 'originals' / Path(path).name
    assert original.is_file() and original.resolve().is_relative_to(root / 'originals')
    raw = original.read_text(encoding='utf-8')
    assert len(raw.encode('utf-16-le')) // 2 == units
    with original.open('rb') as stream:
        assert hashlib.file_digest(stream, 'sha256').hexdigest() == evidence['sourceHash']
    assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,))) == raw
    assert db.execute('SELECT mode FROM analysis_settings WHERE book_id=?', (book,)).fetchone() == ('full',)
    before, after = evidence['oldJob'], evidence['newJob']
    assert db.execute('SELECT id,status,total_segments FROM analysis_jobs ORDER BY id').fetchall() == [(before, 'stale', 2), (after, 'complete', 2)]
    outputs = db.execute('''SELECT o.id,s.job_id,s.start,s.end,o.input_hash,o.source_json,o.status,o.usage,o.reused_from
        FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id ORDER BY o.id''').fetchall()
    assert len(outputs) == 4 and all(r[6] == 'complete' for r in outputs)
    old = {r[2]: r for r in outputs if r[1] == before}
    new = {r[2]: r for r in outputs if r[1] == after}
    assert old.keys() == new.keys() and len(old) == 2
    first, second = sorted(old)
    assert old[first][4] != new[first][4] and new[first][8] is None and new[first][7] == 23
    assert old[second][4:6] == new[second][4:6] and new[second][8] == old[second][0] and new[second][7] is None
    for row in outputs:
        proof = json.loads(row[5])
        expected = raw.encode('utf-16-le')[row[2]*2:row[3]*2].decode('utf-16-le')
        assert proof['text'] == expected and [proof['start'], proof['end']] == [row[2], row[3]]
    changed = json.loads(new[first][5])
    assert changed['hidden'] and '广告文字' in changed['text']
    assert db.execute('SELECT analysis_job_id,COUNT(*),SUM(reported_total) FROM ai_usage_attempts GROUP BY analysis_job_id ORDER BY analysis_job_id').fetchall() == [(before, 2, 46), (after, 1, 23)]
    assert [list(r) for r in db.execute('SELECT start,end FROM read_ranges WHERE book_id=? ORDER BY start', (book,))] == evidence['readBefore']
calls = evidence['mockCalls']
assert len(calls) == 3 and calls[-1]['packet'] == calls[0]['packet']
assert '广告文字' in calls[0]['text'] and '广告文字' not in calls[-1]['text']
for name in ('import-choice', 'analysis-setup', 'long-answer-top', 'long-answer-tail'):
    image = root / f'{name}.png'
    assert image.stat().st_size > 1000 and image.read_bytes()[:8] == b'\x89PNG\r\n\x1a\n'
result = {'verified': True, 'originalAndCanonicalTextPreserved': True,
          'onlyChangedPacketRequested': True, 'oldOutputsRetained': True,
          'readRangesPreserved': True, 'mockCalls': 3, 'reportedMockTokens': 69,
          'realApiCalls': 0, 'nativeScreenshots': 4}
output = root / 'audit.json'
assert not output.exists(), 'Never overwrite native audit evidence'
output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
