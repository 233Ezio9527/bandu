"""Independent counters/SQL/phase audit for completed owned v058 image probes.

Never treats diagnostic callback frames as real input/FPS measurements. PDF
canonical text/highlight checks have separate independent verifiers.
"""
import argparse
import csv
import json
import math
from pathlib import Path
import sqlite3
import statistics
import hashlib

from diagnostic_provenance import digest, regular_path, validate_scope, verify_sealed_launch, write_new


FIXED_INPUTS = {
    'comic': [(1000, 504768933, '9d8a247bb4203a07f7cb57275087afd199ab6f77a3528e8d0f4c534f69069a4d'),
              (10000, 2121754060, 'f5ecf024d7973d64c815cdaea1b8b2b2410dd47145169eb2b5143e17959cdaf6')],
    'pdf': [(500, 253323029, '98d2d83608de6d1f65501532f3d1654b10b3e601572f8c2bdccc7a3a619cfc18'),
            (10000, 2140740031, '0804761db3ef3f2c3d3510f4f4e0ac3b4b795e0d3d19d4ac331cbb67e77fe107')],
}


def phase_named(phases, name):
    found = [p for p in phases if p['name'] == name]
    assert len(found) == 1, f'Exactly one raw stage required: {name}'
    return found[0]


def checked_db(path):
    regular_path(path)
    db = sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone() == (32,)
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
    except BaseException:
        db.close()
        raise
    return db


def prefix_digest(path, count):
    regular_path(path)
    result = hashlib.sha256()
    with path.open('rb') as stream:
        while count:
            chunk = stream.read(min(count, 65536))
            assert chunk, 'Consumed source prefix exceeds the real source file'
            result.update(chunk)
            count -= len(chunk)
    return result.hexdigest()


def audit_import_cancellation(root, phases, kind, marker):
    baseline = phase_named(phases, 'shelf-baseline')
    assert baseline['books'] == 0 and phases[0] == baseline
    for sequence in [1, 2]:
        names = [f'import-start-{sequence}', f'import-cancel-request-{sequence}',
                 f'import-cancelled-{sequence}', f'import-resume-{sequence}', f'import-{sequence}']
        stages = [phase_named(phases, name) for name in names]
        assert [phases.index(p) for p in stages] == sorted(phases.index(p) for p in stages)
        start, requested, cancelled, resumed, imported = stages
        expected_bytes = marker['books'][sequence - 1]['bytes']
        copied = requested['sourceBytesRead']
        assert 8 * 1024 * 1024 <= copied < expected_bytes
        assert copied == cancelled['sourceBytesRead']
        assert requested['sourceChunks'] == cancelled['sourceChunks'] and requested['sourceChunks'] >= 2
        prefix = prefix_digest(Path(marker['books'][sequence - 1]['path']), copied)
        assert requested['copiedSourcePrefixSha256'] == requested['stagedPrefixSha256'] == cancelled['copiedSourcePrefixSha256'] == prefix
        assert start['sourceBytes'] == requested['sourceBytes'] == resumed['sourceBytes'] == expected_bytes
        assert imported['bytes'] == expected_bytes
        assert cancelled['status'] == 'paused'
        assert cancelled['booksBefore'] == cancelled['booksAfter'] == list(range(1, sequence))
        assert start['existingBooks'] == requested['existingBooks'] == cancelled['booksBefore']
        assert cancelled['filesBefore'] == cancelled['filesAfter']
        assert len(cancelled['filesBefore']) == sequence - 1
        partial = [p for p in requested['stagedFiles'] if p not in cancelled['filesBefore']]
        assert len(partial) == 1 and copied <= partial[0]['bytes'] < expected_bytes
        assert all(Path(p['path']).parent.resolve() == (root / 'originals').resolve()
                   for p in requested['stagedFiles'])
        assert not Path(partial[0]['path']).exists(), 'Cancelled staged copy survived'
        expected_snapshot = f'evidence/import-cancelled-{sequence}.sqlite'
        assert cancelled['snapshot'] == expected_snapshot
        db = checked_db(root / expected_snapshot)
        try:
            assert db.execute('SELECT id FROM books ORDER BY id').fetchall() == [(i,) for i in range(1, sequence)]
            assert db.execute('SELECT count(*) FROM original_fingerprints').fetchone() == (sequence - 1,)
            for table in ['ai_explanations', 'idea_runs', 'ai_usage_attempts', 'pdf_documents']:
                assert db.execute(f'SELECT count(*) FROM {table}').fetchone() == (0,), table
            expected_pages = 0 if kind == 'pdf' or sequence == 1 else marker['books'][0]['pages']
            assert db.execute('SELECT count(*) FROM comic_pages').fetchone() == (expected_pages,)
        finally:
            db.close()


def matrix_scale(matrix):
    assert isinstance(matrix, list) and len(matrix) == 16 and all(math.isfinite(v) for v in matrix)
    return max(math.sqrt(sum(matrix[c * 4 + r] ** 2 for r in range(3))) for c in range(3))


def audit_transforms(phases, kind):
    for cycle in range(30):
        reader = phase_named(phases, f'reader-{cycle}')
        before, zoomed, panned, reset = [phase_named(phases, f'{prefix}-{cycle}')
                                        for prefix in ['zoom-before', 'zoom-after', 'pan-after', 'zoom-reset']]
        assert [phases.index(p) for p in [reader, before, zoomed, panned, reset]] == sorted(
            phases.index(p) for p in [reader, before, zoomed, panned, reset])
        assert all(p['cycle'] == cycle and p['book'] == cycle % 2 + 1 and
                   p['readingMode'] == reader['readingMode'] for p in [before, zoomed, panned, reset])
        if kind == 'pdf':
            views = [p['view'] for p in [before, zoomed, panned, reset]]
            for p, view in zip([before, zoomed, panned, reset], views):
                assert p['pdfSurfaces'] == 1 and p['cachedPageImageBytes'] > 0
                assert view['renderedPages'] and view['width'] > 0 and view['height'] > 0
                assert all(math.isfinite(view[k]) for k in ['left', 'top', 'zoom', 'width', 'height'])
                matrix_scale(view['matrix'])
                assert abs(math.hypot(view['matrix'][0], view['matrix'][1]) - view['zoom']) < .000001
            a, z, p, r = views
            assert z['zoom'] >= a['zoom'] * 1.4
            assert abs(p['left'] - z['left']) + abs(p['top'] - z['top']) > 2, 'PDF pan did not move raw viewport'
            assert abs(a['width'] * a['zoom'] - z['width'] * z['zoom']) < .01
            assert abs(a['height'] * a['zoom'] - z['height'] * z['zoom']) < .01
            original, restored = a['anchor'], r['anchor']
            assert reset['sourceBefore'] == original and original['page'] == restored['page']
            assert abs(original['fraction'] - restored['fraction']) <= .02
            assert abs(original['xFraction'] - restored['xFraction']) <= .02
            assert abs(original['zoomRatio'] - restored['zoomRatio']) <= .005
        else:
            a, z, p = [stage['transform'] for stage in [before, zoomed, panned]]
            assert matrix_scale(z) >= matrix_scale(a) * 1.4
            assert abs(p[12] - z[12]) + abs(p[13] - z[13]) >= 8, 'Comic pan did not move raw matrix'
            sources = before['sourceBefore'], reset['visibleComicPages']
            assert sources[0][0]['page'] == sources[1][0]['page']
            assert abs(sources[0][0]['top'] - sources[1][0]['top']) <= 4
            assert reset['zoomDialogs'] == 0
            if reader['readingMode'] == 'scroll':
                assert all(s['zoomDialogs'] == 1 and s['zoomDecodedWidth'] > 0 and
                           s['zoomDecodedHeight'] > 0 for s in [before, zoomed, panned])
            if reader['readingMode'] != 'scroll':
                r = reset['transform']
                assert abs(matrix_scale(r) - matrix_scale(a)) <= .02
                assert abs(r[12] - a[12]) <= 4 and abs(r[13] - a[13]) <= 4


def audit_continuous(phases, kind):
    results = []
    for book in [1, 2]:
        stages = [p for p in phases if p['name'].startswith(f'continuous-{book}-')]
        assert [p['step'] for p in stages] == list(range(25))
        assert stages[-1]['ms'] - stages[0]['ms'] >= 2400
        seen = set()
        offsets = []
        for p in stages:
            assert p['book'] == book and p['readingMode'] == 'scroll'
            if kind == 'pdf':
                view = p['view']
                assert p['pdfSurfaces'] == 1 and view['renderedPages'] and p['cachedPageImageBytes'] > 0
                seen.add(view['anchor']['page'])
                offsets.append(view['top'])
            else:
                assert p['comicSurfaces'] == 1 and p['visibleComicPages']
                assert all(v['decodedWidth'] > 0 and v['decodedHeight'] > 0 for v in p['visibleComicPages'])
                seen.update(v['page'] for v in p['visibleComicPages'])
                offsets.append(p['scrollPixels'])
        assert all(a < b for a, b in zip(offsets, offsets[1:])), 'Continuous reading did not progress'
        assert len(seen) >= 3, 'Continuous workload did not render multiple source pages'
        results.append({'book': book, 'steps': 24, 'elapsedMs': stages[-1]['ms'] - stages[0]['ms'],
                        'distinctSourcePages': sorted(seen)})
    return results


def audit_pdf_canonical(db, book, total_pages, prefix_pages=None):
    pages = total_pages if prefix_pages is None else prefix_pages
    rows = iter(db.execute('SELECT start,body FROM blocks WHERE book_id=? ORDER BY ordinal', [book]))
    cursor, buffer, full = 0, '', hashlib.sha256()
    observed = db.execute('SELECT ordinal,start,end,hash,width,height,rotation FROM pdf_pages WHERE book_id=? ORDER BY ordinal', [book]).fetchall()
    assert len(observed) >= pages
    for expected, row in enumerate(observed[:pages]):
        ordinal, start, end, text_hash, width, height, rotation = row
        assert ordinal == expected and start == cursor
        n = ordinal + 1
        text = '\n'.join([f'PDF PRESSURE SOURCE PAGE {n} OF {total_pages}'] + [
            f'Page {n} line {line:02}: The fox remembers the bridge, the river and the stars. Selection keeps exact source offsets.'
            for line in range(1, 13)])
        canonical = text + '\n'
        assert (width, height, rotation) == (595.0, 842.0, 0)
        assert end == start + len(text) and text_hash == hashlib.sha256(text.encode()).hexdigest()
        while len(buffer) < len(canonical):
            offset, body = next(rows)
            assert offset == cursor + len(buffer)
            buffer += body
        assert buffer[:len(canonical)] == canonical
        buffer = buffer[len(canonical):]
        cursor += len(canonical)
        full.update(canonical.encode())
    if prefix_pages is None or len(observed) == pages:
        assert not buffer and next(rows, None) is None
    return observed[:pages], full.hexdigest(), cursor


def audit_pdf_resume(root, phases, marker, final):
    for book in [1, 2]:
        requested, paused, resumed, completed = [phase_named(phases, f'{stage}-{book}') for stage in
                                                ['index-cancel-request', 'index-paused', 'index-resume', 'indexed']]
        assert [phases.index(p) for p in [requested, paused, resumed, completed]] == sorted(
            phases.index(p) for p in [requested, paused, resumed, completed])
        pages = marker['books'][book - 1]['pages']
        assert 8 <= requested['indexed'] <= paused['indexed'] < pages
        assert resumed['fromIndexed'] == completed['resumedFrom'] == paused['indexed']
        assert paused['pdfSurfaces'] == 0
        assert paused['snapshot'] == f'evidence/pdf-index-paused-{book}.sqlite'
        db = checked_db(root / paused['snapshot'])
        try:
            state = db.execute('SELECT pages,indexed,units,blocks,status FROM pdf_documents WHERE book_id=?', [book]).fetchone()
            assert state == (pages, paused['indexed'], paused['units'], paused['blocks'], 'paused')
            assert db.execute('SELECT count(*) FROM blocks WHERE book_id=?', [book]).fetchone() == (state[3],)
            old_rows, _, units = audit_pdf_canonical(db, book, pages, prefix_pages=paused['indexed'])
            assert len(old_rows) == paused['indexed'] and units == state[2]
            new_rows, _, _ = audit_pdf_canonical(final, book, pages, prefix_pages=paused['indexed'])
            assert old_rows == new_rows, 'Resume changed a committed prefix page/coordinate/hash'
            names = ['ordinal', 'start', 'end', 'hash', 'width', 'height', 'rotation']
            prefix_hash = hashlib.sha256(json.dumps([dict(zip(names, r)) for r in old_rows], separators=(',', ':')).encode()).hexdigest()
            assert paused['prefixSha256'] == completed['prefixSha256'] == prefix_hash
        finally:
            db.close()
        audit_pdf_canonical(final, book, pages)


def audit_sealed(path, root, kind, summary):
    entry = f'lib/{kind}_diagnostics_main.dart'
    launch = verify_sealed_launch(summary, path, root, entry)
    sealed = json.loads(path.read_text(encoding='utf-8-sig'))
    required = {'tool/verify_image_memory_v058.py', 'tool/prepare_image_memory_v058.py',
                'tool/test_verify_image_memory_v058.py', 'tool/diagnostic_provenance.py',
                'tool/freeze_memory_sources.py', 'tool/seal_memory_binaries.py',
                'tool/verify_preserved_memory.py', 'tool/source_manifest_inputs.py',
                'scripts/measurement-launch.ps1', 'scripts/process-memory.ps1', f'scripts/benchmark-{kind}s.ps1'}
    if kind == 'pdf':
        required |= {'tool/verify_pdf_modes_memory.py', 'tool/verify_pdf_index_pressure.py'}
    assert required <= sealed['measurementFiles'].keys(), 'Required image measurement tools missing'
    assert digest(Path(__file__)) == sealed['measurementFiles']['tool/verify_image_memory_v058.py']
    marker = root / f'{kind}-probe-input.json'
    oracle = Path(json.loads(marker.read_text(encoding='utf-8'))['inputManifest'])
    inputs = {str(regular_path(Path(item['path']))): item['sha256'] for item in sealed['measurementInputs']}
    for original in [marker, oracle, root / 'preparation-audit.json']:
        assert inputs.get(str(original.resolve())) == digest(original), original
    return {**launch, 'runtimeAndBinaryFiles': len(sealed['files']),
            'measurementFiles': len(sealed['measurementFiles']), 'measurementInputs': len(inputs)}


def audit(root, kind, sealed_path):
    entry = f'lib/{kind}_diagnostics_main.dart'
    marker_path = validate_scope(entry, root)
    marker = json.loads(marker_path.read_text(encoding='utf-8-sig'))
    process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
    seal = audit_sealed(sealed_path, root, kind, process)
    assert marker['workflowVersion'] == 2 and marker['cyclesPerBook'] == 15
    assert marker['importCancelAfterBytes'] == 8 * 1024 * 1024
    assert marker['continuousSteps'] == 24 and marker['continuousMinimumDistinctPages'] == 3
    assert [(b['pages'], b['bytes'], b['sha256']) for b in marker['books']] == FIXED_INPUTS[kind]
    input_manifest = Path(marker['inputManifest'])
    assert digest(input_manifest) == marker['inputManifestSha256'], 'Input provenance changed'
    report = json.loads((root / 'report.json').read_text(encoding='utf-8-sig'))
    assert not (root / 'error.txt').exists(), 'Failed/partial runs are not successful evidence'
    assert marker['cycles'] == report['cycles'] == 30 and report['verified'] is True
    assert report['requests'] == 0 and report['libraryClosedBeforeReport'] is True
    assert report['screenshotsCaptured'] is False and report['alternateModes'] is True
    phases = report['phases']
    assert phases[-1]['name'] == 'library-closed'
    assert report['workflowVersion'] == 2 and report['cyclesPerBook'] == 15
    assert all(a['ms'] < b['ms'] and a['utcMs'] <= b['utcMs'] for a, b in zip(phases, phases[1:]))
    assert phases == [json.loads(line) for line in (root / 'phases.jsonl').read_text(encoding='utf-8').splitlines()]
    assert report['closedDatabaseSha256'] == phases[-1]['databaseSha256'] == digest(root / 'reader.sqlite')
    assert phases[-1]['databaseBytes'] == (root / 'reader.sqlite').stat().st_size
    audit_import_cancellation(root, phases, kind, marker)
    audit_transforms(phases, kind)
    continuous = audit_continuous(phases, kind)
    with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
        samples = [{key: int(value) for key, value in row.items()} for row in csv.DictReader(stream)]
    assert len(samples) == process['samples'] and len(samples) > 0
    assert all(row['pid'] == seal['processId'] for row in samples)
    assert all(seal['processObservedUtcMs'] <= row['utcMs'] <= seal['completedUtcMs'] for row in samples)
    assert all(a['ms'] < b['ms'] and a['utcMs'] < b['utcMs'] for a, b in zip(samples, samples[1:]))
    origins = [row['utcMs'] - row['ms'] for row in samples]
    assert max(origins) - min(origins) <= 250, 'Raw sampler UTC/elapsed clock drift'
    assert all(seal['processObservedUtcMs'] <= phase['utcMs'] <= seal['completedUtcMs'] for phase in phases)

    assert process['observedChildren'] == 0 and process['childCheckIntervalMs'] == 2000
    assert all(sample['observedChildren'] == 0 for sample in samples)
    assert all(a['utcMs'] <= b['utcMs'] for a, b in zip(samples, samples[1:]))
    for column, key in [('workingSetBytes', 'peakWorkingSetMiB'),
                        ('privateCommitBytes', 'peakPrivateCommitMiB'),
                        ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'),
                        ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
        assert abs(max(row[column] for row in samples) / 1048576 - process[key]) < .00001, key
    for phase in phases:
        nearest = min(samples, key=lambda row: abs(row['utcMs'] - phase['utcMs']))
        assert abs(nearest['utcMs'] - phase['utcMs']) <= 1500, phase['name']
    readers = [phase for phase in phases if phase['name'].startswith('reader-')]
    jumps = [phase for phase in phases if phase['name'].startswith('jump-')]
    closed = [phase for phase in phases if phase['name'].startswith('closed-')]
    assert [phase['cycle'] for phase in readers] == list(range(30))
    assert [phase['cycle'] for phase in closed] == list(range(30)) and len(jumps) == 60
    seen = set()
    for phase in readers + jumps:
        cycle = phase['cycle']
        mode = (['paged', 'scroll', 'spread'][(cycle // 2) % 3] if kind == 'comic'
                else 'paged' if (cycle // 2) % 2 else 'scroll')
        book = cycle % 2 + 1
        assert phase['book'] == book and phase['readingMode'] == mode
        seen.add((book, mode))
        if phase['name'].startswith('jump-'):
            fraction = float(phase['name'].rsplit('-', 1)[1])
            assert fraction in {.5, .99}
            assert phase['page'] == math.floor(marker['books'][book - 1]['pages'] * fraction)
            if kind == 'pdf':
                assert phase['view']['anchor']['page'] == phase['page'], 'Rendered PDF source page differs from requested jump'
            else:
                assert any(p['page'] == phase['page'] and p['decodedWidth'] > 0 and p['decodedHeight'] > 0
                           for p in phase['visibleComicPages']), 'Jump did not render the requested comic source page'
        if kind == 'comic':
            assert phase['comicSurfaces'] == 1 and phase['decodedPageImages'] > 0
            assert 0 < phase['mountedComicPages'] < marker['books'][book - 1]['pages']
            if mode == 'paged':
                assert phase['mountedComicPages'] == 1
            elif mode == 'spread':
                assert phase['mountedComicPages'] <= 2
            else:
                # Product image boxes are >=128 logical pixels and the sliver
                # cache extent is zero: this bound follows viewport geometry.
                assert phase['mountedComicPages'] <= math.ceil(phase['viewportHeight'] / 128) + 2
            assert phase['cachedImageBytes'] <= 32 * 1024 * 1024
        else:
            assert phase['displayPages'] == (1 if mode == 'paged' else marker['books'][book - 1]['pages'])
            assert phase['cachedTextPages'] <= 18 and phase['cachedTextEstimatedBytes'] <= 12 * 1024 * 1024
    expected_modes = ['paged', 'scroll', 'spread'] if kind == 'comic' else ['paged', 'scroll']
    assert seen == {(book, mode) for book in [1, 2] for mode in expected_modes}
    if kind == 'comic':
        assert all(phase['comicSurfaces'] == phase['mountedComicPages'] == 0 for phase in closed)
        assert all(phase['comicCacheFiles'] == phase['zoomDialogs'] == 0 for phase in closed + [phases[-1]])
        assert any(phase['readingMode'] == 'spread' and phase['mountedComicPages'] == 2 for phase in readers + jumps)
    else:
        assert report['extraIndexCancellationOpenClosePairs'] == marker['extraIndexCancellationOpenClosePairs'] == 2
        assert all(phase['pdfSurfaces'] == phase['cachedPageImageBytes'] == 0 for phase in closed + [phases[-1]])
    db = checked_db(root / 'reader.sqlite')
    inputs = []
    try:
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        books = db.execute('SELECT id,path,kind,units FROM books ORDER BY id').fetchall()
        assert len(books) == 2
        for (book_id, source, stored_kind, units), expected in zip(books, marker['books']):
            path = Path(source)
            assert stored_kind == kind and path.resolve().is_relative_to(root.resolve())
            assert path.stat().st_size == expected['bytes'] and digest(path) == expected['sha256']
            original = Path(expected['path'])
            assert original.stat().st_size == expected['bytes'] and digest(original) == expected['sha256']
            if kind == 'comic':
                assert units == expected['pages']
                count, first, last = db.execute('SELECT count(*),min(ordinal),max(ordinal) FROM comic_pages WHERE book_id=?', [book_id]).fetchone()
                assert (count, first, last) == (expected['pages'], 0, expected['pages'] - 1)
            else:
                assert db.execute('SELECT pages,indexed,status,units FROM pdf_documents WHERE book_id=?', [book_id]).fetchone() == (expected['pages'], expected['pages'], 'complete', units)
            inputs.append({'bookId': book_id, 'pages': expected['pages'], 'bytes': expected['bytes'], 'sha256': expected['sha256']})
        for table in ['ai_usage_attempts', 'ai_explanations', 'idea_runs']:
            assert db.execute(f'SELECT count(*) FROM {table}').fetchone() == (0,)
        if kind == 'pdf':
            audit_pdf_resume(root, phases, marker, db)
    finally:
        db.close()
    private = []
    for phase in closed:
        nearest = min(samples, key=lambda row: abs(row['utcMs'] - phase['utcMs']))
        private.append(nearest['privateCommitBytes'] / 1048576)
    reading_samples = [row for row in samples if any(
        reader['utcMs'] <= row['utcMs'] <= end['utcMs'] for reader, end in zip(readers, closed))]
    assert reading_samples
    reading_private = sorted(row['privateCommitBytes'] / 1048576 for row in reading_samples)
    reading_ws = sorted(row['workingSetBytes'] / 1048576 for row in reading_samples)
    return {
        'verified': True, 'entry': entry, 'kind': kind, 'completeBanduAppReleaseDiagnostic': True,
        'workflowVersion': 2, 'readerCycles': 30, 'readerCyclesPerBook': 15,
        'extraPdfIndexCancellationOpenClosePairs': 2 if kind == 'pdf' else 0,
        'distantJumps': 60, 'booksUsedAllModes': True,
        'zoomPanResetCycles': 30, 'actualImportCancelResumePairs': 2,
        'continuousReading': continuous,
        'sealedProvenance': seal,
        'inputs': inputs, 'phases': len(phases), 'osSamples': len(samples),
        'realRequests': 0, 'osPeakWorkingSetMiB': process['osPeakWorkingSetMiB'],
        'osPeakPrivateCommitMiB': process['osPeakPrivateCommitMiB'],
        'private250MiBSoftTargetMet': process['osPeakPrivateCommitMiB'] <= 250,
        'mixedWorkload450MiBTargetMet': process['osPeakPrivateCommitMiB'] <= 450,
        'mixedWorkload600MiBPressureTargetMet': process['osPeakPrivateCommitMiB'] <= 600,
        'readingWindowsSampledPrivateMiB': {'median': statistics.median(reading_private),
            'p95': reading_private[math.ceil(len(reading_private) * .95) - 1], 'peak': max(reading_private)},
        'readingWindowsSampledWorkingSetMiB': {'median': statistics.median(reading_ws),
            'p95': reading_ws[math.ceil(len(reading_ws) * .95) - 1], 'peak': max(reading_ws)},
        'readingWindows450MiBPrivateSoftTargetMet': max(reading_private) <= 450,
        'isolatedOrdinaryWorkloadMeasured': False,
        'closedPrivateMedianCycles5Through14MiB': statistics.median(private[5:15]),
        'closedPrivateMedianLast10MiB': statistics.median(private[20:30]),
        'closedPrivateLast10RangeMiB': [min(private[20:30]), max(private[20:30])],
        'maximumMountedComicPages': max((phase.get('mountedComicPages', 0) for phase in phases), default=0),
        'maximumTextCachePages': max((phase.get('cachedTextPages', 0) for phase in phases), default=0),
        'limits': 'Hidden warm-up callback workload, not ordinary main.dart timing, physical input, GPU FPS, Android PSS or indefinite leak certification. Child processes were checked at 2-second intervals. Memory peaks cover the combined import/read/close workload through completed report, before launcher termination. No forced GC or diagnostic cache clearing; production comic disposal normally clears its image cache. Mixed ordinary/stress process cannot isolate an ordinary-only peak.',
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--kind', choices=['comic', 'pdf'], required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--sealed', type=Path, required=True,
                        help='The measured full-bundle and measurement-input seal; a report flag alone is insufficient.')
    args = parser.parse_args()
    result = audit(args.root.resolve(), args.kind, args.sealed.resolve())
    write_new(args.output, result)
    print(json.dumps({key: value for key, value in result.items() if key != 'inputs'}))


if __name__ == '__main__':
    main()
