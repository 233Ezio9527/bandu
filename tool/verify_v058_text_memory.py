"""Read-only prelaunch/final audit of the owned v058 30-cycle text workload.

SQL payloads stream one canonical block/history record at a time. Output
fingerprints are independent of Dart's diagnostic verified flags.
"""
import argparse
from contextlib import closing
import csv
import datetime
import hashlib
import json
import math
from pathlib import Path
import sqlite3
import statistics

from diagnostic_provenance import digest, regular_path, relative_path, write_new, verify_preserved_measurements, verify_sealed_launch
from verify_v058_text_workflow import validate_input, audit_workflow

SOURCE_SHA = '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
SOURCE_BYTES = 56_800_000
BOOKS, UNITS, CHAPTERS, HISTORY = 10_000, 20_000_000, 20_000, 1000
TINY = '这是仅用于测量书架元数据的生成样本。\n'
HISTORY_BODY = '\n\n'.join(f'### 本地样本 {i}\n\n这是一段生成的 **Markdown**，用于测量历史解释的展开和回收。' for i in range(80))
STABLE_TABLES = ['books', 'book_library', 'chapters', 'companion_settings',
                 'ai_drafts', 'idea_drafts', 'quotes', 'reading_marks', 'ideas']
BASE_STEPS = ['panel-collapsed', 'panel-expanded', 'toolbar-collapsed',
              'toolbar-expanded', 'chrome-hidden', 'chrome-restored']
EXTRA_STEPS = ['night-theme', 'original-theme-restored', 'native-preview-cancelled', 'cover-crop-closed']
READING_DEFAULTS = {'font': 'sans', 'lineHeight': 1.8, 'paragraphGap': .8,
                    'margin': 24, 'hideUnreadTitles': False, 'firstLineIndent': -1,
                    'foreground': 0, 'background': 0}
EXPERIENCE_DEFAULTS = {'autoEnabled': False, 'delaySeconds': 10, 'newContent': 100,
                       'panelSide': 'auto', 'panelFraction': .27, 'panelExpanded': True,
                       'toolbarCollapsed': False, 'toolbarX': 1, 'toolbarY': 1,
                       'chromeHidden': False, 'readingMode': 'scroll', 'pageAnimation': 'none',
                       'tapToTurn': True, 'swipeToTurn': True, 'volumePageTurns': False}


def load(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


def owned_root(path):
    root = regular_path(path)
    assert root.parent == Path('D:/codex-toolchains/benchmarks').resolve()
    assert root.name.startswith('bandu-full-v058-')
    return root


def db_open(path):
    db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True)
    db.execute('PRAGMA query_only=ON')
    db.execute('PRAGMA cache_size=-4096')
    return db


def encoded_row(row):
    return json.dumps(list(row), ensure_ascii=False, separators=(',', ':')).encode('utf-8')


def table_fingerprint(db, table, columns=None, where=''):
    available = [row[1] for row in db.execute(f'PRAGMA table_info({table})')]
    selected = columns or available
    assert selected and set(selected) <= set(available)
    sha, count = hashlib.sha256(), 0
    assert where in {'', ' WHERE id<=10000', ' WHERE book_id<=10000'}
    for row in db.execute(f'SELECT {",".join(selected)} FROM {table}{where} ORDER BY {",".join(selected)}'):
        payload = encoded_row(row)
        sha.update(len(payload).to_bytes(8, 'little'))
        sha.update(payload)
        count += 1
    return {'columns': selected, 'rows': count, 'sha256': sha.hexdigest()}


def canonical_fingerprint(db, source):
    sha8, sha16, cursor, count, largest = hashlib.sha256(), hashlib.sha256(), 0, 0, 0
    for ordinal, start, text in db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'):
        assert ordinal == count and start == cursor
        raw = text.encode('utf-16-le')
        units = len(raw) // 2
        assert units > 0
        largest = max(largest, units)
        cursor += units
        count += 1
        sha8.update(text.encode('utf-8'))
        sha16.update(raw)
    assert cursor == UNITS and sha8.hexdigest() == SOURCE_SHA
    source16 = hashlib.sha256()
    with source.open('r', encoding='utf-8', newline='') as stream:
        while text := stream.read(65536):
            source16.update(text.encode('utf-16-le'))
    assert source16.digest() == sha16.digest()
    # Ascending chapter boundaries consume at most one extra canonical block.
    blocks = iter(db.execute('SELECT start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'))
    at, text = next(blocks)
    raw = text.encode('utf-16-le')

    def boundary(position):
        nonlocal at, text, raw
        if position == UNITS:
            return
        while position >= at + len(raw) // 2:
            at, text = next(blocks)
            raw = text.encode('utf-16-le')
        unit = int.from_bytes(raw[(position-at)*2:(position-at+1)*2], 'little')
        assert not 0xdc00 <= unit <= 0xdfff, 'Chapter splits an astral scalar'

    end, chapters = 0, 0
    for ordinal, title, path, start, stop in db.execute('SELECT ordinal,title,path,start,end FROM chapters WHERE book_id=1 ORDER BY ordinal'):
        assert ordinal == chapters and title == f'合成压力分段 {ordinal + 1}' and path == ''
        assert start == end and start < stop <= UNITS
        assert start in {ordinal * 1000, ordinal * 1000 - 1}
        boundary(start)
        boundary(stop)
        end, chapters = stop, chapters + 1
    assert chapters == CHAPTERS and end == UNITS
    return {'units': cursor, 'blocks': count, 'largestBlockUtf16Units': largest,
            'canonicalSha256Utf8': sha8.hexdigest(), 'canonicalSha256Utf16le': sha16.hexdigest(),
            'chapters': chapters, 'chapterBoundariesScalarSafe': True}


def input_fixture(root, marker):
    assert marker['synthetic'] is True and marker['realRequests'] == 0
    assert marker['schema'] == 12 and marker['books'] == BOOKS and marker['largeBookUnits'] == UNITS
    assert marker['cycles'] == 30 and marker['compactCycles'] is True and marker['v1CompletionUi'] is True
    assert marker['mainChapters'] == CHAPTERS and marker['historyRecords'] == HISTORY
    assert marker['pressureFixture'] is True and marker['historyCharacters'] == len(HISTORY_BODY) * HISTORY == 4_068_000
    assert marker['highlights'] == marker['usageRecords'] == 0
    assert all(marker.get(key, False) is False for key in ['quotaUi', 'analysisUi', 'reportUi', 'ideaUi', 'summaryEditsUi', 'selectiveRestoreOnly'])
    assert Path(marker['fixture']).resolve() == root
    if 'textWorkflowRevision' in marker:
        validate_input(root, marker)
    original = load(root / 'original-before.json')
    source = regular_path(root / 'originals/probe.txt')
    assert original['measuredBeforeDiagnosticAppStarted'] is True
    assert Path(original['path']).resolve() == source and original['sha256'] == SOURCE_SHA
    assert original['bytes'] == source.stat().st_size == SOURCE_BYTES and digest(source) == SOURCE_SHA
    ui = load(root / 'v1-ui-input.json')
    assert ui['synthetic'] is True and ui['realRequests'] == 0 and ui['cycles'] == 30
    for kind, filename in [('cover', 'cover.png'), ('pdf', 'preview.pdf')]:
        item = ui[kind]
        assert item['file'] == filename
        file = regular_path(root / 'v1-ui-input' / filename)
        assert file.stat().st_size == item['bytes'] and digest(file) == item['sha256']
    return source


def database_fingerprints(root, db, baseline=None, workflow=False):
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    source = root / 'originals/probe.txt'
    canonical = canonical_fingerprint(db, source)
    physical_sha, physical_count = hashlib.sha256(), 0
    tiny_bytes = TINY.encode('utf-8')
    tiny_sha = hashlib.sha256(tiny_bytes).hexdigest()
    for book, path, units, blocks, state, kind in db.execute('SELECT id,path,units,blocks,state,kind FROM books WHERE id<=10000 ORDER BY id'):
        assert book == physical_count + 1 and state == 'ready' and kind == 'text'
        expected = source if book == 1 else root / 'originals' / f'{book}.txt'
        actual = regular_path(Path(path))
        assert actual == expected.resolve()
        assert units == (UNITS if book == 1 else len(TINY))
        assert blocks == (canonical['blocks'] if book == 1 else 1)
        sha = digest(actual)
        assert sha == (SOURCE_SHA if book == 1 else tiny_sha)
        assert actual.stat().st_size == (SOURCE_BYTES if book == 1 else len(tiny_bytes))
        physical_sha.update(encoded_row([book, actual.name, actual.stat().st_size, sha]))
        if book != 1:
            assert db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=?', [book]).fetchall() == [(0, 0, TINY)]
        physical_count += 1
    assert physical_count == BOOKS
    count = 0
    for file in (root / 'originals').iterdir():
        assert file.is_file() and not file.is_symlink()
        regular_path(file)
        count += 1
    assert count == physical_count + (2 if workflow else 0)
    history = []
    columns = baseline['historyColumns'] if baseline else [row[1] for row in db.execute('PRAGMA table_info(ai_explanations)')]
    for row in db.execute(f'SELECT {",".join(columns)} FROM ai_explanations WHERE id<=1000 ORDER BY id'):
        value = dict(zip(columns, row))
        assert value['id'] == len(history) + 1 and value['book_id'] == 1
        assert value['content'] == HISTORY_BODY and value['status'] == 'complete'
        assert value['parent_id'] is None and value['reply_to'] is None and value['topic_id'] == value['id']
        base, text = db.execute('SELECT start,body FROM blocks WHERE book_id=1 AND start<=? ORDER BY start DESC LIMIT 1', [value['start']]).fetchone()
        raw = text.encode('utf-16-le')
        assert raw[(value['start']-base)*2:(value['end']-base)*2].decode('utf-16-le') == value['source']
        history.append({'id': value['id'], 'rawRowSha256': hashlib.sha256(encoded_row(row)).hexdigest(),
                        'contentSha256Utf8': hashlib.sha256(value['content'].encode('utf-8')).hexdigest(),
                        'contentUtf8Bytes': len(value['content'].encode('utf-8'))})
    assert len(history) == HISTORY
    tables = {table: table_fingerprint(db, table, baseline['stableTables'][table]['columns'] if baseline else None,
                                     (' WHERE id<=10000' if table == 'books' else
                                      ' WHERE book_id<=10000' if table in {'book_library','chapters','companion_settings','quotes','reading_marks','ideas'} else '') if workflow else '')
              for table in STABLE_TABLES}
    return {'canonical': canonical, 'physicalOriginals': physical_count,
            'physicalOriginalsSha256': physical_sha.hexdigest(), 'historyColumns': columns,
            'historyRows': history, 'stableTables': tables}


def prepare(root, output):
    marker = load(root / 'memory-probe-input.json')
    input_fixture(root, marker)
    assert not (root / 'report.json').exists() and not (root / 'error.txt').exists()
    expected = marker['preparedDatabaseSha256']
    assert digest(root / 'reader.sqlite') == expected
    with closing(db_open(root / 'reader.sqlite')) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (12,)
        result = database_fingerprints(root, db)
        assert db.execute('SELECT source_offset,font_size,chapter_ordinal FROM reading_state WHERE book_id=1').fetchone() == (0, 20, 0)
        assert db.execute('SELECT count(*) FROM read_ranges').fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM reading_visits').fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM api_profiles').fetchone() == (0,)
    assert digest(root / 'reader.sqlite') == expected, 'Read-only preflight changed input'
    result.update(format='bandu-v058-text-memory-independent-before', verified=True,
                  root=str(root), createdUtc=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                  preparedDatabaseSha256=expected, markerSha256=digest(root / 'memory-probe-input.json'),
                  uiInputSha256=digest(root / 'v1-ui-input.json'), appRun=False)
    write_new(output, result)
    return {'prelaunchVerified': True, 'appRun': False, 'books': BOOKS, 'mainChapters': CHAPTERS,
            'historyRows': len(result['historyRows']), 'sourceUnits': UNITS, 'baseline': str(output)}


def expected_phases(workflow=False):
    names = ['shelf-start']
    for cycle in range(30):
        names.append(f'reader-open-{cycle}')
        names.extend(f'v1-{cycle}-{name}' for name in BASE_STEPS)
        if cycle in [0, 29]:
            names.extend(f'v1-{cycle}-{name}' for name in [
                'night-theme', 'original-theme-restored', 'native-preview-ready',
                'native-preview-cancelled', 'cover-crop-ready', 'cover-crop-closed'])
        names.extend(f'reader-{cycle}-{percent}' for percent in [50, 99, 0])
        if cycle in [0, 14, 29]:
            names.extend(f'{name}-{cycle}' for name in ['history', 'history-expanded', 'history-scrolled-tail'])
        names.append(f'shelf-return-{cycle}')
    names.append('shelf-idle')
    assert len(names) == 353
    if workflow:
        from verify_v058_text_workflow import WORKFLOW_NAMES
        names.extend('workflow-' + name for name in WORKFLOW_NAMES)
    return names


def validate_os_sample_binding(samples, launch):
    assert samples and all(row['pid'] == launch['processId'] for row in samples)
    assert all(launch['prelaunchUtcMs'] <= row['utcMs'] <= launch['completedUtcMs'] for row in samples)
    assert launch['processObservedUtcMs'] <= samples[0]['utcMs']
    for row in samples:
        assert all(type(value) is int for value in row.values())
        assert row['ms'] >= 0 and row['workingSetBytes'] > 0 and row['privateCommitBytes'] >= 0
        assert row['osPeakWorkingSetBytes'] >= row['workingSetBytes']
        assert row['osPeakPrivateCommitBytes'] >= row['privateCommitBytes']
        assert row['observedChildren'] == 0
    assert all(a['ms'] <= b['ms'] and a['utcMs'] <= b['utcMs'] for a,b in zip(samples,samples[1:]))
    return {'processId':launch['processId'],'firstSampleUtcMs':samples[0]['utcMs'],
            'lastSampleUtcMs':samples[-1]['utcMs'],'samples':len(samples)}


def audit_cycle(cycle, report, phase_map):
    assert report['verified'] is True and report['synthetic'] is True and 'error' not in report
    assert report['cycle'] == cycle and report['cycles'] == 30 and report['sourceBookId'] == 1
    assert report['forcedGc'] is False and report['globalImageCacheCleared'] is False
    assert report['sourcePositionBefore'] == report['sourcePositionAfter'] == report['sourcePositionDelta'] == 0
    assert report['newUsageAttempts'] == 0
    assert report['mountedImportReviewDialogsAfter'] == report['mountedCoverCropDialogsAfter'] == 0
    metadata = {'books': BOOKS, 'explanations': HISTORY, 'history_characters': 4_068_000,
                'usage_rows': 0, 'quotes': 0, 'ideas': 0}
    assert report['metadataBefore'] == report['metadataAfter'] == metadata
    names = BASE_STEPS + (EXTRA_STEPS if cycle in [0, 29] else [])
    assert [step['name'] for step in report['steps']] == names
    for step in report['steps']:
        assert step['readerStateRetained'] is True and step['savedOffset'] == 0
        expected = dict(EXPERIENCE_DEFAULTS)
        if step['name'] == 'panel-collapsed':
            expected['panelExpanded'] = False
        if step['name'] == 'toolbar-collapsed':
            expected['toolbarCollapsed'] = True
        if step['name'] == 'chrome-hidden':
            expected['chromeHidden'] = True
        assert step['experience'] == expected
        phase = phase_map[f'v1-{cycle}-{step["name"]}']
        assert 0 <= step['utcMs'] - phase['utcMs'] <= 1500
    if cycle in [0, 29]:
        assert report['nightPanelArgb'] == 0xff22262a
        assert report['nativePdfPreviewCancelled'] is True and report['nativePdfPreviewPublishedBook'] is False
        assert report['coverPreviewImageDisposeCalled'] is True
        crop = report['coverCrop']
        assert crop['confirmed'] is True and crop['savedAsBookCover'] is False and crop['zoom'] == 1.5
        assert 0 < crop['previewWidth'] <= 1024 and 0 < crop['previewHeight'] <= 1024
        left, top, width, height = crop['normalizedRect']
        assert all(math.isfinite(value) for value in [left, top, width, height])
        assert left >= 0 and top >= 0 and width > 0 and height > 0
        assert left + width <= 1.000000001 and top + height <= 1.000000001
        assert abs(width * crop['previewWidth'] / (height * crop['previewHeight']) - 2 / 3) <= .000001


def verify_preservation(root, path):
    sealed = load(path)
    assert sealed['entry'] == 'lib/full_app_diagnostics_main.dart'
    assert sealed['sourceOnly'] is False and sealed['sourceAndBinariesVerified'] is True
    assert Path(sealed['library']).resolve() == root
    assert sealed['markerSha256'] == digest(root / 'memory-probe-input.json')
    runtime = 'build/windows/x64/runner/Release/'
    required = {'lib/main.dart', 'lib/full_app_diagnostics_main.dart',
                'lib/diagnostics/v1_completion_probe.dart', runtime + 'bandu_reader.exe', runtime + 'data/app.so'}
    assert required <= set(sealed['files'])
    for relative, expected in sealed['files'].items():
        relative_path(relative)
        target = (root / 'binaries' / relative[len(runtime):] if relative.startswith(runtime)
                  else root / 'sources' / relative)
        regular_path(target)
        assert target.resolve().is_relative_to(root) and digest(target) == expected
    return {'manifest': str(path), 'manifestSha256': digest(path), 'files': len(sealed['files']),
            'probeSourceSha256': sealed['files']['lib/diagnostics/v1_completion_probe.dart'],
            'diagnosticEntrySha256': sealed['files']['lib/full_app_diagnostics_main.dart']}


def verify(root, baseline_path, sealed_path, output):
    before, marker = load(baseline_path), load(root / 'memory-probe-input.json')
    assert before['verified'] and before['appRun'] is False and Path(before['root']).resolve() == root
    assert before['preparedDatabaseSha256'] == marker['preparedDatabaseSha256']
    assert before['markerSha256'] == digest(root / 'memory-probe-input.json')
    assert before['uiInputSha256'] == digest(root / 'v1-ui-input.json')
    input_fixture(root, marker)
    workflow = marker.get('textWorkflowRevision') == 2
    assert not (root / 'error.txt').exists()
    report = load(root / 'report.json')
    assert report['verified'] and report['libraryClosedBeforeReport'] and report['historyMarkdownVerified']
    assert report['v1CompletionUiVerified'] and report['v1CompletionCycleReports'] == 30
    assert report['input'] == marker and report['attemptedRequests'] == (2 if workflow else 0) and report['screenshotsCaptured'] is False
    if workflow:
        assert report['realNetworkRequests'] == 0 and report['syntheticDispatches'] == 2
    assert report['imageCacheLimitMiB'] == 32
    assert all(report.get(key, False) is False for key in ['contentCleanupVerified', 'selectiveRestoreVerified', 'pagingVerified',
                                                         'ideaContextsVerified', 'sourceVersionsVerified', 'encryptedBackupVerified'])
    phases = report['phases']
    assert [phase['name'] for phase in phases] == expected_phases(workflow)
    assert all(a['utcMs'] <= b['utcMs'] and a['ms'] <= b['ms'] for a, b in zip(phases, phases[1:]))
    phase_map = {phase['name']: phase for phase in phases}
    assert max(phase['readerSurfaces'] for phase in phases) <= 5
    assert all(phase['readerSurfaces'] == 0 for phase in phases if phase['name'].startswith('shelf-'))
    assert all(phase['savedHighlightRanges'] == 0 for phase in phases[:353])
    if workflow:
        assert max(phase['savedHighlightRanges'] for phase in phases[353:]) >= 1
    assert {file.name for file in root.glob('v1-ui-cycle-*.json')} == {f'v1-ui-cycle-{i}.json' for i in range(30)}
    for cycle in range(30):
        audit_cycle(cycle, load(root / f'v1-ui-cycle-{cycle}.json'), phase_map)
    with closing(db_open(root / 'reader.sqlite')) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (32,)
        after = database_fingerprints(root, db, before, workflow)
        for key in ['canonical', 'physicalOriginals', 'physicalOriginalsSha256', 'historyColumns', 'historyRows', 'stableTables']:
            assert after[key] == before[key], f'Persistent input changed: {key}'
        for table in ([] if workflow else ['api_profiles', 'ai_usage_attempts', 'analysis_jobs']) + ['reports', 'idea_runs', 'local_fonts',
                      'removed_generated', 'removed_sources', 'file_cleanup']:
            assert db.execute(f'SELECT count(*) FROM {table}').fetchone() == (0,), table
        assert db.execute('SELECT source_offset,font_size,chapter_ordinal FROM reading_state WHERE book_id=1').fetchone() == (0, 20, 0)
        options = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=1').fetchone()[0])
        assert options.get('textFilters', []) == []
        assert {key: options.get(key, value) for key, value in READING_DEFAULTS.items()} == READING_DEFAULTS
        experience = options.get('experience', {})
        assert {key: experience.get(key, value) for key, value in EXPERIENCE_DEFAULTS.items()} == EXPERIENCE_DEFAULTS
        assert db.execute("SELECT count(*) FROM book_library WHERE COALESCE(author,'')<>'' OR content_type<>'novel' OR COALESCE(cover,'')<>''").fetchone() == (0,)
    assert not list(root.rglob('*.secret')) and not (root / 'library-activations').exists()
    memory = load(root / 'process-summary.json')
    with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
        reader = csv.DictReader(stream)
        expected_fields = {'ms','utcMs','workingSetBytes','privateCommitBytes',
                           'osPeakWorkingSetBytes','osPeakPrivateCommitBytes','observedChildren'}
        if workflow:
            expected_fields.add('pid')
        # Current samplers also add PID to retained legacy protocols. Accept
        # that complete extra field only, never duplicate/unknown columns.
        if reader.fieldnames and 'pid' in reader.fieldnames:
            expected_fields.add('pid')
        assert len(reader.fieldnames or []) == len(expected_fields) and set(reader.fieldnames) == expected_fields
        samples = [{key: int(value) for key, value in row.items()} for row in reader]
    assert samples and len(samples) == memory['samples']
    assert memory['observedChildren'] == 0 and memory['childCheckIntervalMs'] == 2000
    assert all(row['observedChildren'] == 0 for row in samples)
    assert all(a['utcMs'] <= b['utcMs'] for a, b in zip(samples, samples[1:]))
    metrics = {}
    for column, name in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'),
                         ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
        metrics[name] = max(row[column] for row in samples) / 1048576
        assert abs(metrics[name] - memory[name]) < .00001, name
    for phase in phases:
        row = min(samples, key=lambda item: abs(item['utcMs'] - phase['utcMs']))
        assert abs(row['utcMs'] - phase['utcMs']) <= 1500
    closed = [phase_map[f'shelf-return-{cycle}'] for cycle in range(30)]
    closed_private = [min(samples, key=lambda row: abs(row['utcMs'] - phase['utcMs']))['privateCommitBytes'] / 1048576 for phase in closed]
    provenance = verify_preservation(root, sealed_path)
    launch = verify_sealed_launch(memory, sealed_path, root, 'lib/full_app_diagnostics_main.dart') if workflow else None
    if launch:
        provenance['launch'] = launch
        provenance['osSampleBinding'] = validate_os_sample_binding(samples, launch)
    workflow_audit = audit_workflow(root, marker, phase_map, samples, memory['pid']) if workflow else None
    if workflow:
        sealed = load(sealed_path)
        assert sealed['measurementInputsVerified'] is True
        provenance['measurement'] = verify_preserved_measurements(sealed, root)
        measurement = sealed['measurementFiles']
        assert {'tool/verify_v058_text_memory.py', 'tool/verify_v058_text_workflow.py',
                'tool/prepare_v058_text_pressure.py', 'scripts/benchmark-full-app.ps1',
                'scripts/process-memory.ps1'} <= set(measurement)
        required_inputs = {regular_path(path) for path in [
            root/'memory-probe-input.json', root/'text-workflow-input.json',
            root/'text-workflow-input/answer.md', root/'original-before.json',
            root/'v1-ui-input.json', root/'v1-ui-input/cover.png',
            root/'v1-ui-input/preview.pdf', baseline_path]}
        assert required_inputs <= {regular_path(Path(item['path'])) for item in sealed['measurementInputs']}
    result = {'verified': True, 'kind': 'independent-v058-complete-app-text-memory', 'root': str(root),
              'books': BOOKS, 'mainSyntheticChapters': CHAPTERS, 'physicalOriginals': BOOKS, 'sourceUnits': UNITS,
              'canonical': after['canonical'], 'historyRowsComparedByteExactly': HISTORY,
              'historyCharacters': len(HISTORY_BODY) * HISTORY, 'cycles': 30, 'distantJumps': 90,
              'longAnswersScrolledToTail': 3, 'v1CycleReports': 30, 'phases': len(phases), 'osSamples': len(samples),
              'extendedWorkflow': workflow_audit,
              'syntheticLogicalRequests': 2 if workflow else 0,
              'actualPhysicalOriginalsAfter': BOOKS + (2 if workflow else 0),
              'realRequests': 0, 'originalLibraryActivatedOrReplaced': False,
              'private250MiBSoftTargetMet': metrics['osPeakPrivateCommitMiB'] <= 250, **metrics,
              'closedPrivateMedianCycles5Through14MiB': statistics.median(closed_private[5:15]),
              'closedPrivateMedianLast10MiB': statistics.median(closed_private[20:30]),
              'closedPrivateLast10RangeMiB': [min(closed_private[20:30]), max(closed_private[20:30])],
              'maxMountedReaderSurfaces': max(phase['readerSurfaces'] for phase in phases),
              'maxMountedElements': max(phase['mountedElements'] for phase in phases),
              'baseline': str(baseline_path), 'baselineSha256': digest(baseline_path), 'preservation': provenance,
              'limits': ('Visible owned-window foreground observations with production callbacks/framework pointer events, controlled local streams and wall-clock warm-up frames; startup/gate wait, snapshots and instrumentation remain inside total sampled peaks. No physical OS gesture/ordinary-latency/displayedFPS claim. ' if workflow else 'Hidden production widget callbacks and wall-clock warm-up frames; ') + 'Synthetic independently cut20k segments, not original chapter titles. No GPU/Android PSS claim. Original30cycles preserve position0 separately from90jumps; workflow extends the same process after them. No diagnostic forcedGC/cache clearing. Trends have no invented indefinite-leak threshold. OS peaks cover through completed closed-library report before launcher termination; child processes checked every2seconds. Physical Android testing remains deferred.'}
    write_new(output, result)
    return {key: value for key, value in result.items() if key not in ['canonical', 'limits']}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--prepare', action='store_true')
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--sealed', type=Path)
    args = parser.parse_args()
    root = owned_root(args.root)
    if args.prepare:
        result = prepare(root, args.output)
    else:
        assert args.baseline and args.sealed, 'Final audit needs independent prelaunch and preserved-source/binary evidence'
        result = verify(root, args.baseline, args.sealed, args.output)
    print(json.dumps(result, ensure_ascii=False))


if __name__ == '__main__':
    main()
