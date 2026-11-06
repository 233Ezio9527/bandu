"""Independently audit source families, immutable bytes, references and workload."""
import argparse
import csv
import hashlib
import json
import sqlite3
import struct
import tempfile
from contextlib import closing
from pathlib import Path, PureWindowsPath

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--mode', choices=['native', 'memory'], required=True)
p.add_argument('--output', type=Path, required=True)
p.add_argument('--sealed', type=Path)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and not a.output.exists()
native = a.mode == 'native'
assert root.name.startswith('source-versions-v051-' if native else 'bandu-full-v052-source-versions')
r = json.loads((root / ('report.json' if native else 'source-versions-probe.json')).read_text(encoding='utf-8'))
assert r['verified'] and r['schema'] == 28
assert r['realApiRequests' if native else 'realRequests'] == 0
assert r['syntheticOnly' if native else 'synthetic']
old, new = r['oldBookId'], r['newBookId']
assert old != new

def owned(value):
    parts = PureWindowsPath(value).parts
    suffix = parts[parts.index(root.name) + 1:]
    assert all(s not in ('.', '..') and ':' not in s for s in suffix)
    path = root.joinpath(*suffix).resolve()
    assert path.is_relative_to(root)
    return path

def digest(file):
    with file.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

original = owned(r['original' if native else 'oldPath'])
updated = owned(r['updated' if native else 'newPath'])
if native:
    old_text, new_text = r['originalText'], r['updatedText']
    assert original.read_text(encoding='utf-8') == old_text
    assert updated.read_text(encoding='utf-8') == new_text
    assert digest(original) == r['originalSha256'] and digest(updated) == r['updatedSha256']
    assert new_text.index(r['quoteText']) == r['matchedStart']
else:
    before = json.loads((root / 'original-before.json').read_text(encoding='utf-8'))
    assert original.stat().st_size == before['bytes'] == 56800000
    assert digest(original) == before['sha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
    with updated.open('rb') as stream:
        prefix = r['prefix'].encode('utf-8')
        assert stream.read(len(prefix)) == prefix
        assert hashlib.file_digest(stream, 'sha256').hexdigest() == before['sha256']
    assert r['newInitialReadUnits'] == 0 and r['initialOldOffset'] == 26902
    assert r['oldUnits'] == 20000000 and r['newUnits'] == 20000000 + len(r['prefix'].encode('utf-16-le')) // 2
    assert r['familyStorageVersions'] == 2 and r['familyStorageRounds'] == 4
    assert r['familyStorageOriginalBytes'] == original.stat().st_size + updated.stat().st_size
    assert r['cycles'] == 4 and r['importPreservedReadRanges'] and r['noForcedGcOrWorkingSetTrimming']
    assert r['matchStatus'] in ['matched', 'ambiguous']
    if r['matchStatus'] == 'matched':
        assert r['matchStart'] == r['quoteStart'] + len(r['prefix'].encode('utf-16-le')) // 2

def canonical_digest(db, book_id):
    result, position, count = hashlib.sha256(), 0, 0
    for start, body in db.execute('SELECT start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (book_id,)):
        assert start == position
        encoded = body.encode('utf-16-le')
        result.update(encoded)
        position += len(encoded) // 2
        count += 1
    units, blocks = db.execute('SELECT units,blocks FROM books WHERE id=?', (book_id,)).fetchone()
    assert position == units and count == blocks
    return result.hexdigest()

def check_database(path, portable=False):
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (28,)
        assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT book_id,revision,parent_book_id FROM book_versions ORDER BY revision').fetchall() == [(old, 1, None), (new, 2, old)]
        heads = db.execute('SELECT current_book_id FROM book_families').fetchall()
        assert heads == [(new,)]
        assert db.execute('SELECT count(*) FROM books').fetchone() == (2,)
        quota_attempt = r.get('syntheticQuotaAttemptId') if native else None
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone() == (1 if quota_attempt else 0,)
        if quota_attempt:
            assert db.execute('SELECT id,book_id,reported_total,state,call_id FROM ai_usage_attempts').fetchall() == [(quota_attempt, old, 5, 'complete', 'synthetic-source-quota-seed')]
            old_quota = json.loads(db.execute('SELECT config FROM companion_settings WHERE book_id=?', (old,)).fetchone()[0])['quota']
            current_quota = json.loads(db.execute('SELECT config FROM companion_settings WHERE book_id=?', (new,)).fetchone()[0])['quota']
            assert old_quota['afterAttemptId'] == 0 and current_quota['afterAttemptId'] == quota_attempt
            assert old_quota['mode'] == current_quota['mode'] == 'pause'
            assert old_quota['limit'] == current_quota['limit'] == 5
        assert db.execute('SELECT count(*) FROM quotes WHERE book_id=?', (old,)).fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM quotes WHERE book_id=?', (new,)).fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM ai_explanations WHERE book_id=?', (new,)).fetchone() == (0,)
        if portable:
            assert dict(db.execute('SELECT id,path FROM books')) == {old: f'originals/{old}.txt', new: f'originals/{new}.txt'}
        for book_id, file in [(old, original), (new, updated)]:
            raw_sha, raw_bytes = db.execute('SELECT sha256,bytes FROM original_fingerprints WHERE book_id=?', (book_id,)).fetchone()
            assert raw_sha == digest(file) and raw_bytes == file.stat().st_size
        if native:
            for book_id, text in [(old, old_text), (new, new_text)]:
                assert canonical_digest(db, book_id) == hashlib.sha256(text.encode('utf-16-le')).hexdigest()
            quote = db.execute('SELECT start,end,body FROM quotes WHERE book_id=?', (old,)).fetchone()
            assert quote == (r['quoteStart'], r['quoteEnd'], r['quoteText'])
            row = db.execute('SELECT book_id,source,content,status FROM ai_explanations WHERE id=?', (r['explanationId'],)).fetchone()
            assert row[0] == old and row[1] == r['quoteText']
            assert row[2] == '离线测试保存的旧版解释，不发起网络请求。' and row[3] == 'complete'
        else:
            for book_id, file in [(old, original), (new, updated)]:
                expected = hashlib.sha256()
                with file.open('r', encoding='utf-8', newline='') as stream:
                    while chunk := stream.read(32768):
                        expected.update(chunk.encode('utf-16-le'))
                assert canonical_digest(db, book_id) == expected.hexdigest()
            assert db.execute('SELECT count(*) FROM read_ranges WHERE book_id=? AND start<=0 AND end>=40', (old,)).fetchone() == (1,)
            assert db.execute('SELECT source_offset,font_size FROM reading_state WHERE book_id=?', (old,)).fetchone()[1] == 22

check_database(root / 'reader.sqlite')
images = {}
if native:
    check_database(owned(r['restored']) / 'reader.sqlite')
    assert r['normalAppEntryUsed'] and r['generationAttempts'] == 0
    def header(stream):
        raw = stream.read(4)
        assert len(raw) == 4
        size, = struct.unpack('<I', raw)
        assert 2 <= size <= 8192
        return json.loads(stream.read(size))
    with owned(r['backup']).open('rb') as stream, tempfile.TemporaryDirectory(dir=root, prefix='versions-audit-') as temp:
        assert stream.read(8) == b'BANDU01\n'
        metadata = header(stream)
        assert metadata['schema'] == 28 and metadata['secrets'] is False
        seen = set()
        while True:
            entry = header(stream)
            if 'end' in entry:
                assert entry['end'] == len(seen) == 3 and stream.read() == b''
                break
            name = entry['name']
            assert name in {'reader.sqlite', f'originals/{old}.txt', f'originals/{new}.txt'} and name not in seen
            target = Path(temp) / Path(name).name
            remaining, h = entry['length'], hashlib.sha256()
            with target.open('xb') as output:
                while remaining:
                    chunk = stream.read(min(65536, remaining))
                    assert chunk
                    output.write(chunk)
                    h.update(chunk)
                    remaining -= len(chunk)
            assert h.hexdigest() == entry['sha256']
            if name == 'reader.sqlite':
                check_database(target, portable=True)
            else:
                assert h.hexdigest() == digest(original if name.endswith(f'/{old}.txt') else updated)
            seen.add(name)
    image_names = ['update-decision.png', 'new-version-reader.png', 'retained-versions.png', 'old-version-reader.png']
    if r.get('syntheticQuotaAttemptId'):
        assert r['quotaBlockedAfterUpdate'] and r['oldSourceUsesCurrentRoundAfterManualReset']
        image_names.append('shared-version-quota.png')
    for name in image_names:
        path = root / name
        with Image.open(path) as image:
            image.verify()
        images[name] = digest(path)
else:
    assert a.sealed is not None
    sealed = json.loads(a.sealed.read_text(encoding='utf-8-sig'))
    assert sealed['sourceAndBinariesVerified'] and Path(sealed['library']).resolve() == root
    assert len(sealed['files']) == 252
    report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
    assert report['verified'] and report['sourceVersionsVerified'] and report['attemptedRequests'] == 0
    assert report['libraryClosedBeforeReport'] and not report['screenshotsCaptured']
    assert len(report['phases']) == 26
    assert report['phases'][-1]['readerSurfaces'] == 0
    counters = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
    assert counters['observedChildren'] == 0
    with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
        samples = list(csv.DictReader(stream))
    assert len(samples) == counters['samples'] and len(samples) > 100
    for column, summary in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB')]:
        assert max(int(row[column]) for row in samples) / 1048576 == counters[summary]
    for column, summary in [('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
        assert max(int(row[column]) for row in samples) / 1048576 == counters[summary]
result = {'verified': True, 'mode': a.mode, 'schema': 28, 'root': str(root), 'rawSourceBytesVerified': True, 'canonicalSourceVersionsVerified': True, 'oldReferencesRetained': True, 'realApiRequests': 0, 'images': images}
if native:
    result['familyQuotaVerified'] = bool(r.get('syntheticQuotaAttemptId'))
if not native:
    result['peakWorkingSetMiB'] = counters['peakWorkingSetMiB']
    result['peakPrivateCommitMiB'] = counters['peakPrivateCommitMiB']
    result['phases'] = len(report['phases'])
    result['sealedFiles'] = len(sealed['files'])
    result['osPeakWorkingSetMiB'] = counters['osPeakWorkingSetMiB']
    result['osPeakPrivateCommitMiB'] = counters['osPeakPrivateCommitMiB']
    result['matchStatus'] = r['matchStatus']
    result['matchScannedUnitsAtProgressCallback'] = r['scannedUnits']
    result['fullSourceMatcherScanMeasured'] = r['scannedUnits'] >= r['newUnits']
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
