"""Small pure-Python auditor guards; these are not App/memory execution evidence."""
import copy
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

import verify_image_memory_v058 as audit


def matrix(scale, x=0, y=0):
    return [scale, 0., 0., 0., 0., scale, 0., 0., 0., 0., 1., 0., x, y, 0., 1.]


def view(page=6, zoom=.5, left=10., top=20.):
    return {'pageNumber': page + 1, 'zoom': zoom, 'left': left, 'top': top,
            'width': 400 / zoom, 'height': 300 / zoom,
            'matrix': matrix(zoom, -left * zoom, -top * zoom), 'renderedPages': [page],
            'anchor': {'page': page, 'fraction': .2, 'xFraction': .1, 'zoomRatio': zoom * 2}}


def transforms(kind):
    phases = []
    for cycle in range(30):
        mode = (['paged', 'scroll', 'spread'][(cycle // 2) % 3] if kind == 'comic'
                else 'paged' if cycle // 2 % 2 else 'scroll')
        base = {'cycle': cycle, 'book': cycle % 2 + 1, 'readingMode': mode}
        before = {'name': f'zoom-before-{cycle}', **base}
        zoomed = {'name': f'zoom-after-{cycle}', **base}
        panned = {'name': f'pan-after-{cycle}', **base}
        reset = {'name': f'zoom-reset-{cycle}', **base}
        if kind == 'pdf':
            for p, raw in zip([before, zoomed, panned, reset],
                              [view(), view(zoom=.85), view(zoom=.85, left=40., top=60.), view()]):
                p.update(view=raw, pdfSurfaces=1, cachedPageImageBytes=1000)
            reset['sourceBefore'] = copy.deepcopy(before['view']['anchor'])
        else:
            for p, raw in zip([before, zoomed, panned, reset],
                              [matrix(1), matrix(2), matrix(2, 40, -30), matrix(1)]):
                p.update(transform=raw, zoomDialogs=int(mode == 'scroll'),
                         zoomDecodedWidth=960, zoomDecodedHeight=1440)
            before['sourceBefore'] = [{'page': 6, 'top': -10.}]
            reset.update(visibleComicPages=[{'page': 6, 'top': -10.}], zoomDialogs=0)
        phases += [{'name': f'reader-{cycle}', **base}, before, zoomed, panned, reset]
    return phases


def continuous(kind):
    phases = []
    for book in [1, 2]:
        for step in range(25):
            p = {'name': f'continuous-{book}-{step}', 'step': step, 'book': book,
                 'readingMode': 'scroll', 'ms': book * 10000 + step * 150}
            if kind == 'pdf':
                p.update(pdfSurfaces=1, cachedPageImageBytes=1000,
                         view=view(page=8 + step // 5, top=step * 200.))
            else:
                p.update(comicSurfaces=1, scrollPixels=step * 200.,
                         visibleComicPages=[{'page': step // 5, 'decodedWidth': 960, 'decodedHeight': 1440}])
            phases.append(p)
    return phases


def text(page, total):
    n = page + 1
    return '\n'.join([f'PDF PRESSURE SOURCE PAGE {n} OF {total}'] + [
        f'Page {n} line {line:02}: The fox remembers the bridge, the river and the stars. Selection keeps exact source offsets.'
        for line in range(1, 13)])


def pdf_db(path, indexed, total=12, books=(1, 2), status='complete'):
    db = sqlite3.connect(path)
    db.executescript('''PRAGMA user_version=32;
      CREATE TABLE pdf_pages(book_id INTEGER,ordinal INTEGER,start INTEGER,end INTEGER,hash TEXT,width REAL,height REAL,rotation INTEGER);
      CREATE TABLE blocks(book_id INTEGER,ordinal INTEGER,start INTEGER,body TEXT);
      CREATE TABLE pdf_documents(book_id INTEGER,pages INTEGER,indexed INTEGER,units INTEGER,blocks INTEGER,status TEXT);''')
    for book in books:
        cursor = 0
        for ordinal in range(indexed):
            body = text(ordinal, total)
            db.execute('INSERT INTO pdf_pages VALUES(?,?,?,?,?,?,?,?)',
                       (book, ordinal, cursor, cursor + len(body), hashlib.sha256(body.encode()).hexdigest(), 595., 842., 0))
            db.execute('INSERT INTO blocks VALUES(?,?,?,?)', (book, ordinal, cursor, body + '\n'))
            cursor += len(body) + 1
        db.execute('INSERT INTO pdf_documents VALUES(?,?,?,?,?,?)', (book, total, indexed, cursor, indexed, status))
    db.commit()
    return db


def cancel_fixture(root, kind):
    (root / 'evidence').mkdir()
    (root / 'originals').mkdir()
    marker = {'books': [{'bytes': 100000000, 'pages': 1000}, {'bytes': 200000000, 'pages': 10000}]}
    for sequence, book in enumerate(marker['books'], 1):
        path = root / f'unit-source-{sequence}'
        with path.open('wb') as stream:
            for _ in range(128):
                stream.write(bytes([sequence]) * 65536)
        book['path'] = str(path)
    phases = [{'name': 'shelf-baseline', 'books': 0}]
    for sequence in [1, 2]:
        books = list(range(1, sequence))
        before = [{'path': str(root / 'originals' / f'kept-{i}'), 'bytes': 100000000} for i in books]
        partial = {'path': str(root / 'originals' / f'cancelled-{sequence}'), 'bytes': 8 * 1024 * 1024}
        prefix = audit.prefix_digest(Path(marker['books'][sequence - 1]['path']), 8 * 1024 * 1024)
        phases += [
            {'name': f'import-start-{sequence}', 'sourceBytes': marker['books'][sequence - 1]['bytes'], 'existingBooks': books},
            {'name': f'import-cancel-request-{sequence}', 'sourceBytesRead': 8 * 1024 * 1024,
             'sourceChunks': 128, 'copiedSourcePrefixSha256': prefix, 'stagedPrefixSha256': prefix,
             'sourceBytes': marker['books'][sequence - 1]['bytes'], 'stagedFiles': before + [partial], 'existingBooks': books},
            {'name': f'import-cancelled-{sequence}', 'sourceBytesRead': 8 * 1024 * 1024, 'status': 'paused',
             'sourceChunks': 128, 'copiedSourcePrefixSha256': prefix,
             'booksBefore': books, 'booksAfter': books, 'filesBefore': before, 'filesAfter': before,
             'snapshot': f'evidence/import-cancelled-{sequence}.sqlite'},
            {'name': f'import-resume-{sequence}', 'sourceBytes': marker['books'][sequence - 1]['bytes']},
            {'name': f'import-{sequence}', 'bytes': marker['books'][sequence - 1]['bytes']},
        ]
        db = sqlite3.connect(root / f'evidence/import-cancelled-{sequence}.sqlite')
        db.executescript('PRAGMA user_version=32; CREATE TABLE books(id INTEGER);')
        for table in ['original_fingerprints', 'ai_explanations', 'idea_runs', 'ai_usage_attempts', 'pdf_documents', 'comic_pages']:
            db.execute(f'CREATE TABLE {table}(id INTEGER)')
        for i in books:
            db.execute('INSERT INTO books VALUES(?)', [i])
            db.execute('INSERT INTO original_fingerprints VALUES(?)', [i])
        if kind == 'comic' and sequence == 2:
            db.executemany('INSERT INTO comic_pages VALUES(?)', [(i,) for i in range(1000)])
        db.commit()
        db.close()
    return marker, phases


def sealed_fixture(root):
    root = root / 'pdf-v058-launch-guard-r2'
    root.mkdir()
    workspace = root / 'bandu-build-v058-unit'
    workspace.mkdir()
    kind = 'pdf'
    entry = f'lib/{kind}_diagnostics_main.dart'
    prefix = 'build/windows/x64/runner/Release/'
    runtime = {}
    for name in [entry, 'lib/main.dart', prefix + 'bandu_reader.exe', prefix + 'data/app.so', prefix + 'flutter_windows.dll']:
        file = root / ('binaries/' + name[len(prefix):] if name.startswith(prefix) else 'sources/' + name)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(b'unit hash fixture, not a native binary')
        runtime[name] = audit.digest(file)
    names = {'tool/verify_image_memory_v058.py', 'tool/prepare_image_memory_v058.py',
             'tool/test_verify_image_memory_v058.py', 'tool/diagnostic_provenance.py',
             'tool/freeze_memory_sources.py', 'tool/seal_memory_binaries.py',
             'tool/verify_preserved_memory.py', 'tool/source_manifest_inputs.py',
             'scripts/measurement-launch.ps1', 'scripts/process-memory.ps1', 'scripts/benchmark-pdfs.ps1',
             'tool/verify_pdf_modes_memory.py', 'tool/verify_pdf_index_pressure.py'}
    measured = {}
    for name in names:
        file = root / 'measurement-sources' / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(Path(audit.__file__).read_bytes() if name == 'tool/verify_image_memory_v058.py' else b'unit measurement fixture')
        measured[name] = audit.digest(file)
        actual = workspace / name
        actual.parent.mkdir(parents=True, exist_ok=True)
        actual.write_bytes(file.read_bytes())
    marker = root / 'pdf-probe-input.json'
    marker.write_text(json.dumps({'inputManifest': str(root / 'oracle.json'), 'synthetic': True,
                                 'realRequests': 0, 'cycles': 30, 'books': [{}, {}],
                                 'alternateModes': True, 'entry': entry}), encoding='utf-8')
    (root / 'oracle.json').write_text('{}', encoding='utf-8')
    (root / 'preparation-audit.json').write_text('{}', encoding='utf-8')
    inputs = []
    for n, original in enumerate([marker, root / 'oracle.json', root / 'preparation-audit.json']):
        relative = f'measurement-inputs/{n}-{original.name}'
        preserved = root / relative
        preserved.parent.mkdir(exist_ok=True)
        preserved.write_bytes(original.read_bytes())
        inputs.append({'path': str(original), 'sha256': audit.digest(original), 'preserved': relative})
    seal = {'entry': entry, 'library': str(root), 'workspace': str(workspace), 'sourceAndBinariesVerified': True, 'sourceOnly': False,
            'measurementInputsVerified': True, 'files': runtime, 'measurementFiles': measured,
            'referenceMeasurementFiles': copy.deepcopy(measured), 'measurementInputs': inputs,
            'markerSha256': audit.digest(marker)}
    path = root / 'seal.json'
    path.write_text(json.dumps(seal), encoding='utf-8')
    bundle = {name[len(prefix):]: sha for name, sha in runtime.items() if name.startswith(prefix)}
    input_hashes = {item['path']: item['sha256'] for item in inputs}
    launch = {'format': 'bandu-sealed-memory-launch-v058', 'entry': entry, 'library': str(root),
              'workspace': str(workspace), 'sealedManifestPath': str(path),
              'sealedManifestSha256': audit.digest(path), 'sealedManifestSha256After': audit.digest(path),
              'processId': 42, 'executablePath': str(root / 'binaries/bandu_reader.exe'),
              'processMainModulePath': str(root / 'binaries/bandu_reader.exe'),
              'executableSha256': bundle['bandu_reader.exe'],
              'prelaunchUtcMs': 1000, 'processObservedUtcMs': 1100, 'completedUtcMs': 9000,
              'bundleFilesBefore': bundle, 'bundleFilesAfter': bundle,
              'measurementFilesBefore': measured, 'measurementFilesAfter': measured,
              'measurementInputsBefore': input_hashes, 'measurementInputsAfter': input_hashes}
    initial = copy.deepcopy(launch)
    for name in ['completedUtcMs', 'sealedManifestSha256After', 'bundleFilesAfter', 'measurementFilesAfter', 'measurementInputsAfter']:
        initial[name] = None
    (root / 'launch-provenance.json').write_text(json.dumps(initial), encoding='utf-8')
    return root, path, seal, {'pid': 42, 'launchProvenance': launch}


class ImageAuditorGuards(unittest.TestCase):
    def test_actual_cancel_sql_snapshots_positive(self):
        for kind in ['pdf', 'comic']:
            with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
                root = Path(directory).resolve()
                marker, phases = cancel_fixture(root, kind)
                audit.audit_import_cancellation(root, phases, kind, marker)

    def test_cancel_flag_does_not_mask_too_short_copy(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            root = Path(directory).resolve()
            marker, phases = cancel_fixture(root, 'pdf')
            phases[2].update(sourceBytesRead=1, verified=True, cancelWorked=True)
            with self.assertRaises(AssertionError):
                audit.audit_import_cancellation(root, phases, 'pdf', marker)

    def test_cancel_flags_do_not_mask_wrong_sql_owner_count(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            root = Path(directory).resolve()
            marker, phases = cancel_fixture(root, 'pdf')
            db = sqlite3.connect(root / 'evidence/import-cancelled-1.sqlite')
            db.execute('INSERT INTO books VALUES(999)')
            db.commit()
            db.close()
            phases[3]['verified'] = True
            with self.assertRaises(AssertionError):
                audit.audit_import_cancellation(root, phases, 'pdf', marker)

    def test_forged_copy_prefix_or_single_chunk_is_rejected(self):
        for mutation in ['prefix', 'chunks']:
            with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
                root = Path(directory).resolve()
                marker, phases = cancel_fixture(root, 'pdf')
                if mutation == 'prefix':
                    phases[2]['stagedPrefixSha256'] = 'f' * 64
                else:
                    phases[2]['sourceChunks'] = phases[3]['sourceChunks'] = 1
                with self.assertRaises(AssertionError):
                    audit.audit_import_cancellation(root, phases, 'pdf', marker)

    def test_surviving_staged_copy_is_rejected(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            root = Path(directory).resolve()
            marker, phases = cancel_fixture(root, 'pdf')
            Path(phases[2]['stagedFiles'][-1]['path']).write_bytes(b'leaked copy')
            with self.assertRaises(AssertionError):
                audit.audit_import_cancellation(root, phases, 'pdf', marker)

    def test_preserved_seal_chain_positive(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            root = Path(directory).resolve()
            root, path, _, summary = sealed_fixture(root)
            self.assertEqual(audit.audit_sealed(path, root, 'pdf', summary)['measurementInputs'], 3)

    def test_seal_flags_do_not_mask_omitted_sampler_or_changed_bundle_or_input(self):
        for mutation in ['sampler', 'binary', 'input', 'escape']:
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
                root = Path(directory).resolve()
                root, path, seal, summary = sealed_fixture(root)
                if mutation == 'sampler':
                    del seal['measurementFiles']['scripts/process-memory.ps1']
                    del seal['referenceMeasurementFiles']['scripts/process-memory.ps1']
                elif mutation == 'binary':
                    (root / 'binaries/data/app.so').write_bytes(b'changed bundle')
                elif mutation == 'input':
                    (root / 'oracle.json').write_text('{"changed":true}', encoding='utf-8')
                else:
                    seal['measurementInputs'][0]['preserved'] = '../escaped.json'
                path.write_text(json.dumps(seal), encoding='utf-8')
                with self.assertRaises(AssertionError):
                    audit.audit_sealed(path, root, 'pdf', summary)

    def test_wrong_observed_process_is_rejected_by_real_shared_verifier(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            root, path, _, summary = sealed_fixture(Path(directory).resolve())
            summary['pid'] = 999
            summary['verified'] = True
            with self.assertRaises(AssertionError):
                audit.audit_sealed(path, root, 'pdf', summary)

    def test_both_raw_transform_protocols_positive(self):
        for kind in ['pdf', 'comic']:
            audit.audit_transforms(transforms(kind), kind)

    def test_flags_do_not_mask_missing_zoom(self):
        phases = transforms('pdf')
        phases[2].update(verified=True, zoomWorked=True, view=copy.deepcopy(phases[1]['view']))
        with self.assertRaises(AssertionError):
            audit.audit_transforms(phases, 'pdf')

    def test_unchanged_pan_is_rejected(self):
        for kind in ['pdf', 'comic']:
            phases = transforms(kind)
            field = 'view' if kind == 'pdf' else 'transform'
            phases[3][field] = copy.deepcopy(phases[2][field])
            with self.assertRaises(AssertionError):
                audit.audit_transforms(phases, kind)

    def test_source_page_reset_drift_is_rejected(self):
        phases = transforms('pdf')
        phases[4]['view']['anchor']['page'] += 1
        with self.assertRaises(AssertionError):
            audit.audit_transforms(phases, 'pdf')

    def test_horizontal_reset_drift_is_rejected(self):
        phases = transforms('pdf')
        phases[4]['view']['anchor']['xFraction'] += .03
        with self.assertRaises(AssertionError):
            audit.audit_transforms(phases, 'pdf')

    def test_zoom_reset_drift_is_rejected(self):
        phases = transforms('pdf')
        phases[4]['view']['anchor']['zoomRatio'] += .01
        with self.assertRaises(AssertionError):
            audit.audit_transforms(phases, 'pdf')

    def test_comic_inverse_transform_drift_is_rejected(self):
        phases = transforms('comic')
        phases[4]['transform'][12] = 5
        with self.assertRaises(AssertionError):
            audit.audit_transforms(phases, 'comic')

    def test_scroll_zoom_requires_its_own_decoded_bitmap(self):
        phases = transforms('comic')
        next(p for p in phases if p['name'].startswith('zoom-after-') and p['readingMode'] == 'scroll')['zoomDecodedWidth'] = 0
        with self.assertRaises(AssertionError):
            audit.audit_transforms(phases, 'comic')

    def test_raw_continuous_protocol_positive(self):
        for kind in ['pdf', 'comic']:
            self.assertEqual([r['steps'] for r in audit.audit_continuous(continuous(kind), kind)], [24, 24])

    def test_continuous_same_page_flags_are_not_enough(self):
        phases = continuous('pdf')
        for p in phases:
            p['view']['anchor']['page'] = 8
            p['continuousWorked'] = True
        with self.assertRaises(AssertionError):
            audit.audit_continuous(phases, 'pdf')

    def test_continuous_missing_step_rejected(self):
        phases = continuous('comic')
        del phases[3]
        with self.assertRaises(AssertionError):
            audit.audit_continuous(phases, 'comic')

    def test_continuous_static_offset_rejected(self):
        phases = continuous('comic')
        phases[3]['scrollPixels'] = phases[2]['scrollPixels']
        with self.assertRaises(AssertionError):
            audit.audit_continuous(phases, 'comic')

    def test_undecoded_continuous_page_rejected(self):
        phases = continuous('comic')
        phases[3]['visibleComicPages'][0]['decodedHeight'] = 0
        with self.assertRaises(AssertionError):
            audit.audit_continuous(phases, 'comic')

    def test_short_continuous_flag_rejected(self):
        phases = continuous('pdf')
        for p in phases:
            p['ms'] = p['step'] * 5
        with self.assertRaises(AssertionError):
            audit.audit_continuous(phases, 'pdf')

    def test_canonical_positive_and_wrong_offset_or_hash_rejected(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            db = pdf_db(Path(directory) / 'canonical.sqlite', 12)
            try:
                rows, _, units = audit.audit_pdf_canonical(db, 1, 12)
                self.assertEqual(len(rows), 12)
                self.assertGreater(units, 0)
                db.execute('UPDATE pdf_pages SET start=start+1 WHERE book_id=1 AND ordinal=2')
                with self.assertRaises(AssertionError):
                    audit.audit_pdf_canonical(db, 1, 12)
                db.execute('UPDATE pdf_pages SET start=start-1,hash=? WHERE book_id=1 AND ordinal=2', ['a' * 64])
                with self.assertRaises(AssertionError):
                    audit.audit_pdf_canonical(db, 1, 12)
            finally:
                db.close()

    def test_actual_sql_partial_resume_prefix_and_tamper_guard(self):
        with tempfile.TemporaryDirectory(prefix='bandu-image-auditor-') as directory:
            root = Path(directory).resolve()
            (root / 'evidence').mkdir()
            final = pdf_db(root / 'reader.sqlite', 12)
            phases = []
            marker = {'books': [{'pages': 12}, {'pages': 12}]}
            try:
                for book in [1, 2]:
                    path = root / f'evidence/pdf-index-paused-{book}.sqlite'
                    paused = pdf_db(path, 8, books=(book,), status='paused')
                    rows, _, units = audit.audit_pdf_canonical(paused, book, 12, prefix_pages=8)
                    names = ['ordinal', 'start', 'end', 'hash', 'width', 'height', 'rotation']
                    prefix = hashlib.sha256(json.dumps([dict(zip(names, r)) for r in rows], separators=(',', ':')).encode()).hexdigest()
                    paused.close()
                    phases += [{'name': f'index-cancel-request-{book}', 'indexed': 8},
                               {'name': f'index-paused-{book}', 'indexed': 8, 'units': units, 'blocks': 8,
                                'pdfSurfaces': 0, 'snapshot': f'evidence/pdf-index-paused-{book}.sqlite', 'prefixSha256': prefix},
                               {'name': f'index-resume-{book}', 'fromIndexed': 8},
                               {'name': f'indexed-{book}', 'resumedFrom': 8, 'prefixSha256': prefix}]
                audit.audit_pdf_resume(root, phases, marker, final)
                final.execute('UPDATE pdf_pages SET hash=? WHERE book_id=1 AND ordinal=0', ['b' * 64])
                phases[3]['verified'] = True
                with self.assertRaises(AssertionError):
                    audit.audit_pdf_resume(root, phases, marker, final)
            finally:
                final.close()


if __name__ == '__main__':
    unittest.main()
