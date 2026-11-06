"""Independently verify the retained synthetic v058 restore/memory evidence."""
import argparse
from contextlib import closing
import csv
import hashlib
import json
from pathlib import Path
import sqlite3
import struct
import math
import re
import statistics

from diagnostic_provenance import regular_path, verify_sealed_launch, write_new

SOURCE_SHA = '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
SOURCE_BYTES = 56800000


def load(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def owned(root, value):
    path = regular_path(Path(value))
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
        assert meta['schema'] == 32 and meta['books'] == 1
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


def expected_phases():
    return ['restore-reader-large-source-ready', 'restore-maintenance-route-ready',
            'restore-before-large-export', 'restore-large-export-complete'] + [
        f'restore-{stage}-{cycle}' for cycle in range(4)
        for stage in ['dependency-ui', 'reviewed', 'prepared', 'discarded']
    ] + ['restore-complete-original-library-retained']


def finite_number(value):
    assert type(value) in {int, float} and math.isfinite(value), value
    return value


def audit_memory(root, report, probe, inputs, sealed_path):
    """Strict v058 raw memory/process audit; never activates or modifies a library."""
    assert not (root / 'error.txt').exists(), 'Failed/partial App execution is not successful memory evidence'
    assert report['input'] == inputs and report['verified'] is True
    assert report['selectiveRestoreVerified'] is True and report['libraryClosedBeforeReport'] is True
    assert report['historyMarkdownVerified'] is False and report['contentCleanupVerified'] is False
    assert report['attemptedRequests'] == report['realNetworkRequests'] == 0
    assert report.get('textWorkflowRevision') is None and probe['verified'] is True
    memory = load(root / 'process-summary.json')
    launch = verify_sealed_launch(memory, sealed_path, root, 'lib/full_app_diagnostics_main.dart')
    assert memory['pid'] == launch['processId'] and type(memory['pid']) is int and memory['pid'] > 0
    assert Path(memory['report']).resolve() == root / 'report.json'
    assert memory['observedChildren'] == 0 and memory['childCheckIntervalMs'] == 2000
    assert memory['windowStyle'] == 'Hidden' and memory.get('textWorkflowRevision') is None
    arguments = memory['arguments']
    assert isinstance(arguments, list) and all(isinstance(a, str) for a in arguments)
    libraries = [a[len('--library='):].strip('"') for a in arguments if a.startswith('--library=')]
    assert len(libraries) == 1 and Path(libraries[0]).resolve() == root
    assert report['screenshotsCaptured'] is ('--no-screenshots' not in arguments)
    engine = memory['requestedEngine']
    assert engine in {'default', 'skia', 'impeller'}
    expected_renderer = 'platform default' if engine == 'default' else f'--renderer={engine}'
    assert report['rendererArgument'] == expected_renderer
    assert [a for a in arguments if a.startswith('--renderer=')] == ([] if engine == 'default' else [expected_renderer])
    columns = ['pid', 'ms', 'utcMs', 'workingSetBytes', 'privateCommitBytes',
               'osPeakWorkingSetBytes', 'osPeakPrivateCommitBytes', 'observedChildren']
    with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
        reader = csv.DictReader(stream)
        assert reader.fieldnames and len(reader.fieldnames) == len(set(reader.fieldnames))
        assert set(columns) <= set(reader.fieldnames), 'Raw PID/time/WS/private fields are required'
        samples = []
        for raw in reader:
            assert set(raw) == set(reader.fieldnames)
            assert all(isinstance(raw[key], str) and re.fullmatch(r'[0-9]+', raw[key]) for key in columns), raw
            samples.append({key: int(raw[key]) for key in columns})
    assert type(memory['samples']) is int and len(samples) == memory['samples'] and len(samples) >= 10
    assert all(row['pid'] == memory['pid'] and row['observedChildren'] == 0 for row in samples)
    assert all(launch['processObservedUtcMs'] <= row['utcMs'] <= launch['completedUtcMs'] for row in samples)
    for row in samples:
        assert 0 < row['workingSetBytes'] <= row['osPeakWorkingSetBytes']
        assert 0 < row['privateCommitBytes'] <= row['osPeakPrivateCommitBytes']
    for before, after in zip(samples, samples[1:]):
        assert 0 < after['ms'] - before['ms'] <= 1500, 'Raw memory sample gap/reorder'
        assert 0 < after['utcMs'] - before['utcMs'] <= 1500, 'Raw UTC gap/reorder'
        assert after['osPeakWorkingSetBytes'] >= before['osPeakWorkingSetBytes']
        assert after['osPeakPrivateCommitBytes'] >= before['osPeakPrivateCommitBytes']
    sampler_origins = [row['utcMs'] - row['ms'] for row in samples]
    assert max(sampler_origins) - min(sampler_origins) <= 250, 'Sampler elapsed/UTC clock drift or reset'
    peaks = {}
    for column, key in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'),
                        ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
        peak = max(row[column] for row in samples) / 1048576
        assert abs(peak - finite_number(memory[key])) < .00001, key
        peaks[key] = peak
    phases = report['phases']
    assert [p['name'] for p in phases] == expected_phases(), 'Missing/reordered/extra restore workflow phase'
    assert load(root / 'stage.json') == phases[-1], 'Final raw stage differs from report'
    assert all(type(p['ms']) is int and type(p['utcMs']) is int for p in phases)
    assert all(a['ms'] < b['ms'] and a['utcMs'] < b['utcMs'] for a, b in zip(phases, phases[1:]))
    app_origins = [p['utcMs'] - p['ms'] for p in phases]
    assert max(app_origins) - min(app_origins) <= 250, 'App elapsed/UTC clock drift or reset'
    assert launch['prelaunchUtcMs'] - 250 <= min(app_origins) <= phases[0]['utcMs']
    assert launch['prelaunchUtcMs'] - 250 <= min(sampler_origins) <= samples[0]['utcMs']
    assert phases[0]['readerSurfaces'] == 1 and all(p['mountedElements'] > 0 for p in phases)
    assert finite_number(report['peakRssMiB']) <= peaks['osPeakWorkingSetMiB'] + .01
    coverage = []
    for phase in phases:
        assert launch['processObservedUtcMs'] <= phase['utcMs'] <= launch['completedUtcMs']
        before = [row for row in samples if row['utcMs'] <= phase['utcMs']]
        after = [row for row in samples if row['utcMs'] >= phase['utcMs']]
        assert before and after, f'Phase is outside sampled process lifetime: {phase["name"]}'
        left, right = before[-1], after[0]
        assert phase['utcMs'] - left['utcMs'] <= 1500 and right['utcMs'] - phase['utcMs'] <= 1500, phase['name']
        assert 0 < finite_number(phase['rssMiB']) <= finite_number(phase['peakRssMiB']) <= peaks['osPeakWorkingSetMiB'] + .01
        coverage.append({'name': phase['name'], 'utcMs': phase['utcMs'],
                         'sampleBeforeUtcMs': left['utcMs'], 'sampleAfterUtcMs': right['utcMs'],
                         'sampleBeforeWorkingSetBytes': left['workingSetBytes'], 'sampleAfterWorkingSetBytes': right['workingSetBytes'],
                         'sampleBeforePrivateCommitBytes': left['privateCommitBytes'], 'sampleAfterPrivateCommitBytes': right['privateCommitBytes']})
    assert all(a['peakRssMiB'] <= b['peakRssMiB'] for a, b in zip(phases, phases[1:]))
    assert [row['cycle'] for row in probe['cycles']] == list(range(4))
    for cycle in probe['cycles']:
        i = cycle['cycle']
        dependency = phases[4 + i * 4]
        reviewed, prepared, discarded = phases[5 + i * 4:8 + i * 4]
        assert type(cycle['elapsedMs']) is int and 0 < prepared['ms'] - reviewed['ms'] <= cycle['elapsedMs'] <= discarded['ms'] - dependency['ms']
        assert cycle['archiveSha256'] == probe['archiveSha256']
    return {'samples': len(samples), **peaks, 'processId': memory['pid'], 'launchProvenance': launch,
            'maximumSampleGapMs': max(b['ms'] - a['ms'] for a, b in zip(samples, samples[1:])),
            'samplerClockOriginRangeMs': [min(sampler_origins), max(sampler_origins)],
            'appClockOriginRangeMs': [min(app_origins), max(app_origins)],
            'rawPhaseCoverage': coverage,
            'postLastSampleSealVerificationMs': launch['completedUtcMs'] - samples[-1]['utcMs'],
            'rawEvidenceSha256': {name: digest(root / name) for name in
                ['process-memory.csv', 'process-summary.json', 'report.json', 'stage.json', 'launch-provenance.json', 'selective-restore-probe.json', 'memory-probe-input.json']},
            'memorySummary': memory}



def audit_workload(root):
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
            assert scalar(db, 'PRAGMA user_version') == 32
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

    return report, probe, inputs, entries


def audit(root, sealed_path):
    root = regular_path(root)
    assert root.parent == Path('D:/codex-toolchains/benchmarks').resolve()
    assert root.name.startswith('bandu-full-v058-restore-') and root.is_dir()
    report, probe, inputs, entries = audit_workload(root)
    memory = audit_memory(root, report, probe, inputs, sealed_path)
    peak = memory['osPeakPrivateCommitMiB']
    return {
        'verified': True, 'kind': 'independent-v058-selective-restore-memory-audit',
        'memoryRoot': str(root), 'cycles': 4, 'sourceUnits': 20000000,
        'originalAndEveryCanonicalBlockVerified': True, 'completeGeneratedBodiesCompared': 1000,
        'mergedBooks': 2, 'mergedGeneratedRecords': 2000, 'mergedPayloadBytes': 134872000,
        'archiveEntries': entries, 'originalLibraryRetained': True, 'activationPublished': False,
        'realApiRequests': 0, **memory,
        'softTargetMiB': 250, 'softTargetMet': peak <= 250,
        'mixedPressure600MiBSoftTargetMet': peak <= 600,
        'candidateRequirementsComplete': False,
        'limits': 'Dedicated hidden callback restore workload with bounded warm-up frames. Strict v058 launch/PID/clock/CSV/stage checks do not claim physical-input latency, foreground FPS, Android PSS, ordinary-only steady-state or indefinite leak proof. Samples cover all App phases through report completion; post-report seal verification tail is separately reported.'
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--memory-root', type=Path, required=True)
    parser.add_argument('--sealed', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    assert args.output.resolve().parent == Path(__file__).resolve().parent.parent / 'artifacts'
    assert not args.output.exists(), 'Append-only evidence: never overwrite an earlier audit'
    result = audit(args.memory_root.resolve(), args.sealed.resolve())
    write_new(args.output, result)
    print(json.dumps({key: result[key] for key in ['verified', 'samples', 'osPeakWorkingSetMiB', 'osPeakPrivateCommitMiB', 'softTargetMet']}))


if __name__ == '__main__':
    main()
