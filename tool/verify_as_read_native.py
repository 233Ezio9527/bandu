"""Audit only the owned synthetic 0.28 native reader fixture, without network."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('as-read-v028-')
evidence = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
assert evidence['verified'] and evidence['schema'] == 18
assert evidence['realApiCalls'] == 0 and evidence['seededReadRange'] == [0, 3000]
assert evidence['settingsWaitMs'] >= 11500 and evidence['afterLastMovementMs'] >= 9500
assert evidence['latestActionVerified'] and evidence['unreadTailNotSent']
assert not (root / 'error.txt').exists()
calls = evidence['mockCalls']
assert 1 <= len(calls) <= 64
original = root / 'originals/book.txt'
with original.open('rb') as stream:
    assert hashlib.file_digest(stream, 'sha256').hexdigest() == evidence['originalSha256']
raw = original.read_text(encoding='utf-8')
encoded = raw.encode('utf-16-le')
with sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (18,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    book, units = db.execute('SELECT id,units FROM books').fetchone()
    assert units == len(encoded) // 2
    assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks ORDER BY ordinal')) == raw
    assert db.execute('SELECT mode,status FROM analysis_jobs WHERE id=?', (evidence['job'],)).fetchone() in (
        ('asRead', 'paused'), ('asRead', 'complete'))
    read = list(db.execute('SELECT start,end FROM read_ranges WHERE book_id=? ORDER BY start', (book,)))
    outputs = db.execute('''SELECT s.start,s.end,o.source_json,o.status,o.usage
        FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id
        WHERE s.job_id=? ORDER BY o.id''', (evidence['job'],)).fetchall()
    assert len(outputs) == len(calls)
    for row, call in zip(outputs, calls):
        start, end, proof_json, status, usage = row
        proof = json.loads(proof_json)
        assert status == 'complete' and usage == 17
        text = encoded[start * 2:end * 2].decode('utf-16-le')
        assert proof['text'] == text and [proof['start'], proof['end']] == [start, end]
        assert proof['hidden'] == [] and call['input']['原文'] == text
        assert '未读结局秘密' not in text
        # Whitespace is not required to receive a dwell mark, matching dispatch.
        for offset, char in enumerate(text):
            if not char.isspace():
                assert any(a <= start + offset < b for a, b in read)
    assert db.execute('''SELECT COUNT(*),SUM(reported_total) FROM ai_usage_attempts
        WHERE analysis_job_id=?''', (evidence['job'],)).fetchone() == (len(calls), 17 * len(calls))
for name in ('waiting-in-settings', 'reader-after-idle', 'long-answer-paused', 'long-answer-latest'):
    image = root / f'{name}.png'
    assert image.stat().st_size > 1000 and image.read_bytes()[:8] == b'\x89PNG\r\n\x1a\n'
result = {'verified': True, 'originalAndCanonicalTextPreserved': True,
          'allRequestedTextActuallyRead': True, 'unreadTailNotSent': True,
          'settingsWaitMs': evidence['settingsWaitMs'],
          'afterLastMovementMs': evidence['afterLastMovementMs'],
          'mockCalls': len(calls), 'reportedMockTokens': 17 * len(calls),
          'realApiCalls': 0, 'nativeScreenshots': 4}
output = root / 'audit.json'
assert not output.exists(), 'Never overwrite native audit evidence'
output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
