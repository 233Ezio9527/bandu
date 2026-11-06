"""Read-only independent audit of the owned Windows history-policy fixture."""
import argparse
import hashlib
import json
import sqlite3
from contextlib import closing
from pathlib import Path, PureWindowsPath

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.parent.name == 'integration'
assert root.name.startswith('history-scope-v048-')
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert r['verified'] and r['syntheticOnly'] and r['realApiRequests'] == 0
assert r['syntheticStreamRequests'] == 1
for flag in ['historyFoldedByActualStoredReadPolicy', 'explicitRevealDidNotWidenReadRanges',
             'dispatchAfterRevealRejected', 'scopeChangeRevokedReveal', 'originalRecordsPreserved']:
    assert r[flag]
assert r['rangesBeforeAndAfterReveal'] == [{'start': 0, 'end': 40}]
assert r['positionBeforeReveal'] == r['positionAfterReveal'] == 0
assert r['positionAfterExplicitScopeChange'] == 1
assert r['vaultReadsBeforeReveal'] == r['vaultReadsAfterReveal'] == 1
parts = PureWindowsPath(r['source']).parts
suffix = parts[parts.index(root.name) + 1:]
assert all(s not in ('.', '..') and ':' not in s for s in suffix)
source = root.joinpath(*suffix).resolve()
assert source.is_relative_to(root) and source.stat().st_size == 56800000
with source.open('rb') as stream:
    digest = hashlib.file_digest(stream, 'sha256').hexdigest()
assert digest == r['sourceSha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA cache_size=-4096')
    assert tuple(db.execute('PRAGMA user_version').fetchone()) == (26,)
    assert tuple(db.execute('PRAGMA quick_check').fetchone()) == ('ok',)
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert [tuple(x) for x in db.execute('SELECT start,end FROM read_ranges')] == [(0, 40)]
    assert tuple(db.execute('SELECT source_offset,font_size FROM reading_state').fetchone()) == (1, 22)
    assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 1
    assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()[0] == 1
    assert db.execute('SELECT task FROM ai_usage_attempts').fetchone()[0] == 'ideaDiscussion'
    note = dict(db.execute('SELECT * FROM ideas WHERE id=?', (r['ideaId'],)).fetchone())
    run = dict(db.execute('SELECT * FROM idea_runs WHERE id=?', (r['runId'],)).fetchone())
    assert run['book_id'] == note['book_id'] == r['bookId']
    assert run['idea_id'] == note['id'] and run['status'] == 'complete'
    assert note['explanation_id'] == r['originId']
    assert json.loads(run['snapshot'])['notes'][0]['body'] == note['body']
    h, units, ordinal = hashlib.sha256(), 0, 0
    for n, start, body in db.execute('SELECT ordinal,start,body FROM blocks ORDER BY ordinal'):
        assert n == ordinal and start == units
        h.update(body.encode('utf-8'))
        units += len(body.encode('utf-16-le')) // 2
        ordinal += 1
    assert units == 20000000 and h.hexdigest() == digest
images = {}
for name in ['history-folded.png', 'history-warning.png', 'history-revealed.png', 'history-refolded.png']:
    file = root / name
    with Image.open(file) as im:
        im.load()
        assert im.width >= 1000 and im.height >= 600
    images[name] = hashlib.sha256(file.read_bytes()).hexdigest()
assert images['history-folded.png'] == images['history-refolded.png']
assert len(set(images.values())) == 3
result = {'verified': True, 'sourceUnits': 20000000, 'sourceBytes': 56800000,
          'storedRangeAndPositionChecked': True, 'revealDidNotGrantDispatch': True,
          'originalRowsAndUsagePreserved': True, 'realApiRequests': 0,
          'syntheticStreamRequests': 1, 'images': images,
          'profilePeakRssMiB': r['profilePeakRssMiB'],
          'profileIsNotReleasePrivateCommit': True,
          'observerCallbackNotPhysicalLifecycle': True, 'visualReviewRequired': True}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
