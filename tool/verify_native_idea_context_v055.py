"""Audit the owned Windows native context workflow and its canonical sources."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path, PureWindowsPath
import sqlite3

p = argparse.ArgumentParser()
p.add_argument('--root', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('idea-context-v055-')
assert root.parent.name == 'integration' and root.parent.parent.name == 'artifacts'
assert not a.output.exists() and not (root / 'error.txt').exists()
evidence = json.loads((root / 'verification.json').read_text(encoding='utf-8'))
assert evidence['verified'] and evidence['schema'] == 29 and evidence['realApiRequests'] == 0
assert evidence['syntheticRequests'] == 1 and evidence['usageOwner'] == evidence['books'][0]

def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    db.row_factory = sqlite3.Row
    assert db.execute('PRAGMA user_version').fetchone()[0] == 29
    assert db.execute('PRAGMA quick_check').fetchone()[0] == 'ok'
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 2
    for row in db.execute('SELECT id,path FROM books'):
        recorded = PureWindowsPath(row['path'])
        assert recorded.parts[1:6] == ('bandu-prototype', 'artifacts', 'integration', root.name, 'originals')
        assert len(recorded.parts) == 7 and recorded.name in ['0.txt', '1.txt']
        path = root / 'originals' / recorded.name
        assert path.resolve().is_relative_to(root)
        assert digest(path) == evidence['sourceHashes'][str(row['id'])]
    first, second = evidence['ideas']
    current = db.execute('SELECT * FROM ideas WHERE id=?', (first,)).fetchone()
    attachments = json.loads(current['attachments'])
    assert len(attachments) == 1 and attachments[0]['key'] == evidence['retainedOriginalKey']
    revision = json.loads(db.execute('SELECT context FROM idea_revisions WHERE idea_id=?', (first,)).fetchone()[0])
    assert len(revision['attachments']) == 2
    assert revision['attachments'][1]['key'] == evidence['removedContextKey']
    run = db.execute('SELECT * FROM idea_runs WHERE id=?', (evidence['run'],)).fetchone()
    snapshot = json.loads(run['snapshot'])
    assert run['book_id'] == evidence['usageOwner'] and run['status'] == 'complete'
    assert snapshot['crossBook'] and snapshot['ids'] == [first, second]
    assert {item['book'] for item in snapshot['sourceBooks']} == set(evidence['books'])
    assert [item['book'] for item in snapshot['notes']] == evidence['books']
    assert [tuple(row) for row in db.execute('SELECT book_id,task FROM ai_usage_attempts')] == [(evidence['usageOwner'], 'ideaSummary')]
    target = evidence['navigation']
    assert target['book'] == evidence['books'][1]
    canonical = b''.join(row[0].encode('utf-16-le') for row in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (target['book'],)))
    quote = canonical[target['start'] * 2:target['end'] * 2].decode('utf-16-le')
    assert quote == target['text']
    for note in snapshot['notes']:
        for item in note['attachments']:
            raw = b''.join(row[0].encode('utf-16-le') for row in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (item['book'],)))
            text = raw[item['start'] * 2:item['end'] * 2].decode('utf-16-le')
            assert text == item['text']
            assert hashlib.sha256(text.encode('utf-8')).hexdigest() == item['sourceHash']
screenshots = {}
for name in ['contexts-before-removal', 'cross-book-summary', 'source-details', 'other-book-source']:
    path = root / (name + '.png')
    assert path.is_file() and path.read_bytes().startswith(b'\x89PNG\r\n\x1a\n')
    screenshots[path.name] = digest(path)
result = {'verified': True, 'root': str(root), 'books': evidence['books'],
          'removedContextRetainedInRevision': True, 'frozenNotesAndPerBookPolicies': True,
          'navigation': target, 'canonicalQuoteSha256': hashlib.sha256(quote.encode('utf-8')).hexdigest(),
          'syntheticRequests': 1, 'realApiRequests': 0, 'usageOwner': evidence['usageOwner'],
          'screenshots': screenshots, 'visualReviewRequired': True,
          'limits': 'Windows native mouse interaction; no physical Android claim.'}
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
