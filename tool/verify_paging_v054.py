"""Independently audit paging coverage, trusted source identity and OS counters."""
import argparse
from contextlib import closing
import csv
import hashlib
import json
from pathlib import Path
import sqlite3

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--sealed', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v054-paging')
assert not a.output.exists()
def read(name):
    return json.loads((root / name).read_text(encoding='utf-8-sig'))
marker, report, probe, counters = map(read, ['memory-probe-input.json', 'report.json', 'paging-probe.json', 'process-summary.json'])
assert marker['synthetic'] and marker['pagingOnly'] and marker['realRequests'] == 0
assert report['verified'] and report['pagingVerified'] and report['attemptedRequests'] == 0
assert report['libraryClosedBeforeReport'] and not report['screenshotsCaptured']
assert probe['verified'] and probe['synthetic'] and probe['realRequests'] == 0
assert probe['units'] == 20000000 and probe['forwardPages'] == 160 and probe['backPages'] == 96
assert probe['peakSurfaces'] <= 8 and probe['coverageVerified']
assert abs(probe['beforeClose'] - probe['reopened']) <= 150
assert len(probe['positions']) == 256
previous = probe['initial']
for i, page in enumerate(probe['positions']):
    direction, step = (1, i) if i < 160 else (-1, i - 160)
    assert (page['direction'], page['step']) == (direction, step)
    assert page['start'] > previous if direction > 0 else page['start'] < previous
    previous = page['start']
forward = [probe['initial']] + [page['start'] for page in probe['positions'][:160]]
for i, page in enumerate(probe['positions'][160:224]):
    assert page['start'] == forward[-2 - i], ('cached canonical return', i, page['start'], forward[-2 - i])
source = root / 'originals/probe.txt'
with source.open('rb') as stream:
    source_digest = hashlib.file_digest(stream, 'sha256').hexdigest()
assert source_digest == marker['sourceSha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
assert source.stat().st_size == marker['sourceBytes'] == 56800000
expected = hashlib.sha256()
with source.open('r', encoding='utf-8', newline='') as stream:
    while text := stream.read(32768):
        expected.update(text.encode('utf-16-le'))
with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (28,)
    assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert db.execute('SELECT count(*) FROM books').fetchone() == (1,)
    assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone() == (0,)
    actual, offset, count = hashlib.sha256(), 0, 0
    prefix = bytearray()
    for start, text in db.execute('SELECT start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'):
        assert start == offset
        body = text.encode('utf-16-le')
        actual.update(body)
        if start < probe['coveredEnd']:
            prefix.extend(body[:max(0, (probe['coveredEnd'] - start) * 2)])
        offset += len(body) // 2
        count += 1
    assert offset == 20000000 and actual.hexdigest() == expected.hexdigest()
    assert db.execute('SELECT units,blocks FROM books').fetchone() == (offset, count)
    assert db.execute('SELECT start,end FROM chapters').fetchall() == [(0, 20000000)]
    options = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=1').fetchone()[0])
    assert options['experience']['readingMode'] == 'paged'
    end = probe['initial']
    for start, stop in sorted(probe['visibleRanges']):
        assert 0 <= start < stop <= 20000000
        if start > end:
            assert not bytes(prefix[end * 2:start * 2]).decode('utf-16-le').strip(), (end, start)
        end = max(end, stop)
    assert end == probe['coveredEnd']
seal = json.loads(a.sealed.read_text(encoding='utf-8-sig'))
assert seal['sourceAndBinariesVerified'] and Path(seal['library']).resolve() == root
assert len(seal['files']) >= 256
assert counters['observedChildren'] == 0
with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
    rows = list(csv.DictReader(stream))
assert len(rows) == counters['samples'] and len(rows) > 100
metrics = {}
for column, key in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'),
                    ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
    value = max(int(row[column]) for row in rows) / 1048576
    assert abs(counters[key] - value) < 0.0001, key
    metrics[key] = value
assert len(report['phases']) == 20
result = {'verified': True, 'root': str(root), 'units': 20000000, 'sourceSha256': source_digest,
          'forwardPages': 160, 'backPages': 96, 'exactCachedCanonicalReturns': 64,
          'crossWindowCoverageChecked': True,
          'sourceAndBinaryFiles': len(seal['files']), 'phases': len(report['phases']),
          'samples': len(rows), 'realRequests': 0, 'metrics': metrics,
          'limitations': 'Callback navigation; not foreground FPS, Android PSS, GPU or physical-device gesture evidence.'}
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
