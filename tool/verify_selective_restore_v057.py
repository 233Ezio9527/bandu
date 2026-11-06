"""Independently verify the retained synthetic v057 restore/memory evidence."""
import argparse
from contextlib import closing
import csv
import hashlib
import json
from pathlib import Path
import sqlite3
import struct

SOURCE_SHA = '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
SOURCE_BYTES = 56800000


def load(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def owned(root, value):
    path = Path(value).resolve()
    assert path.is_relative_to(root), value
    return path


def database(path):
    db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True)
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA query_only=ON')
    db.execute('PRAGMA cache_size=-4096')
    return db


def scalar(db, sql, args=()):
    return db.execute(sql, args).fetchone()[0]


def archive_entries(path):
    """Stream every real archive payload and independently check entry SHA."""
    with path.open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'

        def header():
            raw = stream.read(4)
            if not raw:
                return None
            assert len(raw) == 4
            count = struct.unpack('<I', raw)[0]
            assert 2 <= count <= 8192
            data = stream.read(count)
            assert len(data) == count
            return json.loads(data)

        meta = header()
        assert meta['format'] == 'bandu-library' and not meta['secrets']
        assert meta['schema'] == 31 and meta['books'] == 1
        entries = []
        saw_end = False
        while True:
            item = header()
            if item is None:
                break
            if 'end' in item:
                assert item['end'] == len(entries)
                assert not stream.read(1)
                saw_end = True
                break
            remaining = item['length']
            assert isinstance(remaining, int) and remaining >= 0
            sha = hashlib.sha256()
            while remaining:
                chunk = stream.read(min(65536, remaining))
                assert chunk
                remaining -= len(chunk)
                sha.update(chunk)
            assert sha.hexdigest() == item['sha256'], item['name']
            entries.append(item)
        assert saw_end and len(entries) == 2
        assert {entry['name'] for entry in entries} == {'reader.sqlite', 'originals/1.txt'}
        return entries


parser = argparse.ArgumentParser()
parser.add_argument('--memory-root', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = args.memory_root.resolve()
assert root.parent == Path('D:/codex-toolchains/benchmarks').resolve()
assert root.name.startswith('bandu-full-v057-restore-') and root.is_dir()
assert args.output.resolve().parent == Path(__file__).resolve().parent.parent / 'artifacts'
report = load(root / 'report.json')
probe = load(root / 'selective-restore-probe.json')
inputs = load(root / 'memory-probe-input.json')
assert report['verified'] and report['selectiveRestoreVerified'] and report['libraryClosedBeforeReport']
assert report['attemptedRequests'] == 0 and probe['realApiRequests'] == 0
assert inputs['synthetic'] and inputs['selectiveRestoreOnly'] and inputs['payloadConstructionBeforeAppLaunch']
assert probe['cycleCount'] == 4 and not probe['backupActivated']
assert probe['onlyFinalPreparedSnapshotRetained'] and probe['noForcedGcOrWorkingSetTrimming']
assert probe['personalDigestBefore'] == probe['personalDigestAfter']
assert 1 <= probe['maximumMountedFamilyRows'] <= 12
assert len(probe['cycles']) == 4 and all(row['books'] == 2 and row['generatedRecords'] == 2000 and not row['activated'] for row in probe['cycles'])
archive = owned(root, probe['archive'])
assert digest(archive) == probe['archiveSha256']
entries = archive_entries(archive)
merged = owned(root, probe['retainedPreparedDirectory'])
assert merged.parent == root / 'restored-libraries'
assert digest(merged / 'reader.sqlite') == probe['cycles'][-1]['preparedDatabaseSha256']
assert not (root / 'library-activations').exists()

with closing(database(root / 'reader.sqlite')) as local, closing(database(merged / 'reader.sqlite')) as copied:
    for db in [local, copied]:
        assert scalar(db, 'PRAGMA user_version') == 31
        assert scalar(db, 'PRAGMA integrity_check') == 'ok'
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert scalar(local, 'SELECT count(*) FROM books') == 1
    assert scalar(copied, 'SELECT count(*) FROM books') == 2
    assert scalar(copied, 'SELECT count(*) FROM book_families') == 2
    assert scalar(copied, 'SELECT count(*) FROM ai_explanations') == 2000
    assert scalar(copied, 'SELECT sum(length(CAST(content AS BLOB))) FROM ai_explanations') == 134872000
    assert scalar(copied, 'SELECT count(*) FROM ideas') == 40
    assert scalar(copied, 'SELECT count(*) FROM file_cleanup') == 0
    assert scalar(copied, 'SELECT count(*) FROM ai_usage_attempts') == 0
    assert scalar(copied, 'SELECT count(*) FROM removed_generated') == 0
    assert scalar(copied, 'SELECT count(*) FROM removed_sources') == 0
    assert scalar(copied, 'SELECT count(*) FROM ai_drafts') == 2
    new_book = scalar(copied, 'SELECT max(id) FROM books')
    for row in copied.execute('SELECT id,path,units FROM books ORDER BY id'):
        original = owned(merged, row['path'])
        assert row['units'] == 20000000 and original.stat().st_size == SOURCE_BYTES
        assert digest(original) == SOURCE_SHA
        cursor = copied.execute('SELECT start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (row['id'],))
        position, sha = 0, hashlib.sha256()
        for start, body in cursor:
            assert start == position
            position += len(body.encode('utf-16-le')) // 2
            sha.update(body.encode('utf-8'))
        assert position == 20000000 and sha.hexdigest() == SOURCE_SHA
    originals = local.execute('SELECT id,content FROM ai_explanations ORDER BY id')
    restored = copied.execute('SELECT id,content FROM ai_explanations WHERE book_id=? ORDER BY id', (new_book,))
    for row, target in zip(originals, restored, strict=True):
        expected = hashlib.sha256(row['content'].encode()).digest()
        assert target['id'] != row['id']
        assert hashlib.sha256(target['content'].encode()).digest() == expected
    assert scalar(copied, 'SELECT body FROM idea_drafts WHERE name=?', (f'new:{new_book}:0',)) == '保留的合成点子草稿'
    original = Path(scalar(local, 'SELECT path FROM books WHERE id=1')).resolve()
    assert original.is_relative_to(root) and digest(original) == SOURCE_SHA

memory = load(root / 'process-summary.json')
with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
    samples = list(csv.DictReader(stream))
assert len(samples) >= 10 and len(samples) == memory['samples']
assert all(int(row['observedChildren']) == 0 for row in samples)
os_peak = max(float(row['osPeakPrivateCommitBytes']) for row in samples) / 1048576
assert abs(os_peak - memory['osPeakPrivateCommitMiB']) < 0.01
result = {
    'verified': True, 'kind': 'independent-v057-selective-restore-memory-audit',
    'memoryRoot': str(root), 'cycles': 4, 'sourceUnits': 20000000,
    'originalAndEveryCanonicalBlockVerified': True, 'completeGeneratedBodiesCompared': 1000,
    'mergedBooks': 2, 'mergedGeneratedRecords': 2000, 'mergedPayloadBytes': 134872000,
    'archiveEntries': entries, 'originalLibraryRetained': True, 'activationPublished': False,
    'realApiRequests': 0, 'samples': len(samples), 'osPeakPrivateCommitMiB': os_peak,
    'softTargetMiB': 250, 'softTargetMet': os_peak <= 250,
    'memorySummary': memory, 'candidateRequirementsComplete': False,
}
args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({key: result[key] for key in ['verified', 'samples', 'osPeakPrivateCommitMiB', 'softTargetMet']}))
