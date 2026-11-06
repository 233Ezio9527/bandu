"""Independent audit of the full matching scan and many-image Release workload."""
import argparse
from contextlib import closing
import csv
import hashlib
import json
from pathlib import Path
import sqlite3
import zipfile

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--sealed', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v053-source-images')
assert not a.output.exists()
def read(name):
    return json.loads((root / name).read_text(encoding='utf-8-sig'))
def owned(value):
    path = Path(value).resolve()
    assert path.is_relative_to(root) and path.is_file()
    return path
def digest(file):
    with file.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()
marker, report, r, images, before = map(read, ['memory-probe-input.json', 'report.json',
    'source-versions-probe.json', 'many-images-probe.json', 'original-before.json'])
assert marker['synthetic'] and marker['realRequests'] == 0 and marker['fullSourceScan'] and marker['manyImages']
assert report['verified'] and report['sourceVersionsVerified'] and report['manyImagesVerified']
assert report['attemptedRequests'] == 0 and report['libraryClosedBeforeReport']
assert not report['screenshotsCaptured'] and report['imageCacheLimitMiB'] == 32
assert len(report['phases']) == 60 and report['phases'][-1]['readerSurfaces'] == 0
assert r['verified'] and images['verified'] and r['realRequests'] == images['realRequests'] == 0
assert r['noForcedGcOrWorkingSetTrimming'] and images['noForcedGcOrWorkingSetTrimming']
old, new, image_id = r['oldBookId'], r['newBookId'], images['bookId']
assert len({old, new, image_id}) == 3
old_path, new_path, image_path = map(owned, [r['oldPath'], r['newPath'], images['path']])
tail, prefix = marker['uniqueTail'], r['prefix']
old_units = 20000000 + len(tail.encode('utf-16-le')) // 2
new_units = old_units + len(prefix.encode('utf-16-le')) // 2
assert r['oldUnits'] == old_units and r['newUnits'] == new_units
assert r['matchStatus'] == 'matched' and r['scannedUnits'] == new_units
assert r['quoteStart'] == 20000000 and r['quoteEnd'] == old_units
assert r['matchStart'] == 20000000 + len(prefix.encode('utf-16-le')) // 2
assert r['familyStorageVersions'] == 2 and r['familyStorageRounds'] == 4
assert r['familyStorageOriginalBytes'] == old_path.stat().st_size + new_path.stat().st_size
assert r['newInitialReadUnits'] == 0 and r['initialOldOffset'] == 26902 and r['cycles'] == 4
with old_path.open('rb') as stream:
    remaining, h = 56800000, hashlib.sha256()
    while remaining:
        chunk = stream.read(min(65536, remaining))
        assert chunk
        h.update(chunk)
        remaining -= len(chunk)
    assert h.hexdigest() == before['seedSha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
    assert stream.read() == tail.encode('utf-8')
assert digest(old_path) == before['sha256'] and old_path.stat().st_size == before['bytes']
with new_path.open('rb') as stream:
    assert stream.read(len(prefix.encode('utf-8'))) == prefix.encode('utf-8')
    assert hashlib.file_digest(stream, 'sha256').hexdigest() == before['sha256']
assert digest(root / 'many-images.epub') == digest(image_path) == marker['imageArchiveSha256']
assert image_path.stat().st_size == marker['imageArchiveBytes']
expected = {f'OEBPS/Images/image{i:03}.png' for i in range(64)}
assert set(images['visited']) == expected and images['distinctImages'] == 64
assert images['cycles'] == 2 and images['visits'] == 128 and images['phaseSampleEveryVisits'] == 4
assert images['peakCacheBytes'] <= 32 * 1024 * 1024 and images['readTextUnits'] == 0
asset_hashes = set()
with zipfile.ZipFile(image_path) as z:
    assert {n for n in z.namelist() if n.endswith('.png')} == expected
    assert z.testzip() is None
    for name in sorted(expected):
        with z.open(name) as stream:
            h = hashlib.file_digest(stream, 'sha256').hexdigest()
        asset_hashes.add(h)
        cached = image_path.parent / '.bandu-epub-cache' / image_path.name / name
        assert cached.is_file() and digest(cached) == h
        with Image.open(cached) as im:
            assert im.size == (768, 1024)
            im.verify()
assert len(asset_hashes) == 64
with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (28,)
    assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert db.execute('SELECT count(*) FROM books').fetchone() == (3,)
    assert set(db.execute('SELECT current_book_id FROM book_families')) == {(new,), (image_id,)}
    assert db.execute('SELECT book_id,revision,parent_book_id FROM book_versions WHERE book_id IN (?,?) ORDER BY revision', (old, new)).fetchall() == [(old, 1, None), (new, 2, old)]
    assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone() == (0,)
    for book, path, units in [(old, old_path, old_units), (new, new_path, new_units)]:
        expected_hash = hashlib.sha256()
        with path.open('r', encoding='utf-8', newline='') as stream:
            while text := stream.read(32768):
                expected_hash.update(text.encode('utf-16-le'))
        actual, offset, count = hashlib.sha256(), 0, 0
        for start, text in db.execute('SELECT start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,)):
            assert start == offset
            body = text.encode('utf-16-le')
            actual.update(body); offset += len(body) // 2; count += 1
        assert actual.hexdigest() == expected_hash.hexdigest() and offset == units
        assert db.execute('SELECT units,blocks FROM books WHERE id=?', (book,)).fetchone() == (units, count)
        assert db.execute('SELECT bytes,sha256 FROM original_fingerprints WHERE book_id=?', (book,)).fetchone() == (path.stat().st_size, digest(path))
    assert db.execute('SELECT body FROM quotes WHERE book_id=?', (old,)).fetchone() == (tail,)
    assert db.execute('SELECT count(*) FROM read_ranges WHERE book_id=?', (image_id,)).fetchone() == (0,)
    assert db.execute('SELECT units,blocks FROM books WHERE id=?', (image_id,)).fetchone() == (0, 0)
    assert db.execute('SELECT count(*) FROM epub_runs WHERE book_id=? AND image IS NOT NULL', (image_id,)).fetchone() == (64,)
seal = json.loads(a.sealed.read_text(encoding='utf-8-sig'))
assert seal['sourceAndBinariesVerified'] and Path(seal['library']).resolve() == root
assert len(seal['files']) == 254
counters = read('process-summary.json')
assert counters['observedChildren'] == 0
with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as f:
    rows = list(csv.DictReader(f))
assert len(rows) == counters['samples'] and len(rows) > 100
for column, summary in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'),
    ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
    assert max(int(row[column]) for row in rows) / 1048576 == counters[summary]
result = dict(verified=True, synthetic=True, realRequests=0, fullSourceMatcherScanMeasured=True,
    scannedUnits=r['scannedUnits'], uniqueTailMatchStart=r['matchStart'], distinctImages=64,
    imageVisits=128, phases=60, peakImageCacheBytes=images['peakCacheBytes'], peakLiveImages=images['peakLiveImages'],
    peakWorkingSetMiB=counters['peakWorkingSetMiB'], peakPrivateCommitMiB=counters['peakPrivateCommitMiB'],
    osPeakWorkingSetMiB=counters['osPeakWorkingSetMiB'], osPeakPrivateCommitMiB=counters['osPeakPrivateCommitMiB'],
    rawAndCanonicalSourcesVerified=True, allImagesAndCachesVerified=True, sealedFiles=len(seal['files']))
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
