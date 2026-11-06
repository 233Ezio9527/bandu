"""Independent r2 workflow audit; flags never replace raw rows/content/OS data."""
from contextlib import closing
import hashlib
import json
import re
from pathlib import Path
import sqlite3

from diagnostic_provenance import digest, regular_path

TAIL = 'TEXT-WORKFLOW-V058-LONG-ANSWER-END\n'
ANALYSIS = '{"summary":"Synthetic controlled analysis; no external knowledge.","facts":[]}'
WORKFLOW_NAMES = ['begin', 'copy-cancelled', 'index-cancelled', 'import-recovered',
                  'cross-paragraph-selection', 'stream-reading-start',
                  *[f'stream-page-{i}' for i in range(4)], 'stream-font-change',
                  'long-answer-complete', 'long-answer-tail',
                  'analysis-reading-start', 'analysis-reading-page', 'analysis-paused', 'closed']


def load(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


def expected_answer_sha():
    sha = hashlib.sha256()
    tail = b'\n\n' + TAIL.encode('ascii')
    unit = b'### Synthetic memory paragraph\n\n' + b'Offline original-reading workload. ' * 64 + b'\n\n'
    remaining = 3_500_000 - len(tail)
    while remaining:
        piece = unit[:remaining]
        sha.update(piece)
        remaining -= len(piece)
    sha.update(tail)
    return sha.hexdigest()


def validate_input(root, marker):
    run = re.search(r'-r([1-9][0-9]*)$', root.name)
    assert run and int(run[1]) >= 2
    assert marker['textWorkflowRevision'] == 2
    assert marker['expectedSyntheticRequests'] == 2 and marker['requireOsForeground'] is True
    path = regular_path(root / 'text-workflow-input.json')
    assert digest(path) == marker['textWorkflowInputSha256']
    data = load(path)
    assert data['format'] == 'text-workflow-input-v058-r2' and data['synthetic'] is True
    assert data['realNetworkRequests'] == 0 and data['expectedSyntheticRequests'] == 2
    assert data['requireOsForeground'] is True
    answer = regular_path(root / 'text-workflow-input/answer.md')
    assert answer.is_relative_to(root) and answer.stat().st_size == 3_500_000
    assert data['answer']['file'] == 'answer.md' and data['answer']['bytes'] == 3_500_000
    assert digest(answer) == data['answer']['sha256'] == expected_answer_sha()
    assert data['source'] == {'relative': 'originals/probe.txt', 'bytes': 56_800_000,
                              'units': 20_000_000,
                              'sha256': '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'}
    return data


def validate_events(report, phase_map, samples, process_id):
    assert report['format'] == 'text-workflow-v058-r2' and report['synthetic'] is True
    assert report['realNetworkRequests'] == 0
    assert report['expectedSyntheticRequests'] == report['syntheticFactories'] == report['syntheticDispatches'] == 2
    assert report['processId'] == process_id > 0
    assert report['forcedGc'] is False and report['cacheTrimmed'] is False
    events = report['events']
    assert [e['name'] for e in events] == WORKFLOW_NAMES
    assert [e['sequence'] for e in events] == list(range(len(WORKFLOW_NAMES)))
    assert all(a['utcMs'] <= b['utcMs'] for a, b in zip(events, events[1:]))
    for event in events:
        assert event['processId'] == event['foregroundProcessId'] == process_id
        assert event['foregroundThreadId'] > 0 and event['foregroundWindow'] > 0
        assert event['ownWindowForegroundObserved'] is True
        assert 0 <= event['utcMs'] - event['observationUtcMs'] <= 5000
        phase = phase_map['workflow-' + event['name']]
        assert 0 <= event['utcMs'] - phase['utcMs'] <= 1500
        nearest = min(samples, key=lambda sample: abs(sample['utcMs'] - event['utcMs']))
        assert abs(nearest['utcMs'] - event['utcMs']) <= 1500
    by_name = {e['name']: e for e in events}
    assert by_name['copy-cancelled']['status'] == 'paused'
    assert by_name['copy-cancelled']['bookId'] is None
    assert by_name['copy-cancelled']['sourceBytesRead'] >= 1_048_576
    assert by_name['index-cancelled']['status'] == 'paused'
    assert by_name['index-cancelled']['lastProgress']['blocks'] >= 64
    assert 0 < by_name['index-cancelled']['lastProgress']['units'] < 20_000_000
    book = report['recoveredBookId']
    assert report['cancelledBookId'] > 10000 and book > report['cancelledBookId']
    assert by_name['import-recovered']['bookId'] == book
    assert by_name['import-recovered']['status'] == 'imported'
    for name in ['cross-paragraph-selection', 'stream-reading-start',
                 *[f'stream-page-{n}' for n in range(4)], 'stream-font-change',
                 'analysis-reading-start', 'analysis-reading-page']:
        assert by_name[name]['bookId'] == book
        assert by_name[name]['ranges'] and all(0 <= a < b <= 20_000_000 for a,b in by_name[name]['ranges'])
    assert by_name['cross-paragraph-selection']['pointerEvents'] == 15
    pages = report['pageObservations']
    assert len(pages) == 4
    starts = []
    for index, page in enumerate(pages):
        assert page['step'] == index and page['bookId'] == book and page['mode'] == 'paged'
        assert page['ranges'] and all(0 <= a < b <= 20_000_000 for a, b in page['ranges'])
        starts.append(page['ranges'][0][0])
        assert by_name[f'stream-page-{index}']['complete'] is False
    assert all(a < b for a, b in zip(starts, starts[1:]))
    assert by_name['stream-reading-start']['chunks'] == 1
    changed = by_name['stream-font-change']
    assert changed['fontSize'] == pages[-1]['fontSize'] + 2
    assert changed['chunks'] >= 2 and changed['complete'] is False
    assert by_name['long-answer-complete']['outputBytes'] == 3_500_000
    assert by_name['analysis-reading-start']['jobId'] == by_name['analysis-reading-page']['jobId'] == report['analysisJobId']
    assert by_name['analysis-reading-page']['complete'] is False
    assert by_name['analysis-reading-start']['mountedLongAnswerUnits'] == 3_500_000
    assert by_name['analysis-reading-page']['mountedLongAnswerUnits'] == 3_500_000
    assert by_name['analysis-reading-page']['ranges'][0][0] > by_name['analysis-reading-start']['ranges'][0][0]
    assert by_name['long-answer-tail']['extentAfter'] <= 1
    scrolling = report['longAnswerScroll']
    assert len(scrolling) == 12 and any(p['pixels'] > 0 for p in scrolling)
    assert scrolling[-1]['extentAfter'] <= 1
    tail = report['longAnswerTail']
    assert TAIL.rstrip() in tail['text']
    assert tail['dataUnits'] == 3_500_000 and tail['dataSha256'] == expected_answer_sha()
    a, b = tail['tailRect'], tail['viewportRect']
    assert len(a) == len(b) == 4 and a[0] < a[2] and a[1] < a[3] and b[0] < b[2] and b[1] < b[3]
    assert max(a[0], b[0]) < min(a[2], b[2]) and max(a[1], b[1]) < min(a[3], b[3])
    return by_name


def audit_transport(root):
    path = root / 'text-workflow-transport.jsonl'
    rows = [json.loads(line) for line in path.read_text(encoding='utf-8').splitlines()]
    assert [r['sequence'] for r in rows] == list(range(len(rows)))
    assert all(a['utcMs'] <= b['utcMs'] for a, b in zip(rows, rows[1:]))
    dispatch = [r for r in rows if r['event'] == 'dispatch']
    assert [r['task'] for r in dispatch] == ['explanation', 'analysis']
    assert not [r for r in rows if r['event'] not in {'dispatch', 'chunk', 'complete'}]
    assert all(r['networkConnections'] == 0 for r in rows if r['event'] in {'dispatch', 'complete'})
    completed = [r for r in rows if r['event'] == 'complete']
    assert [r['task'] for r in completed] == ['explanation', 'analysis']
    for task in ['explanation', 'analysis']:
        chunks = [r for r in rows if r['event'] == 'chunk' and r['task'] == task]
        assert [r['chunk'] for r in chunks] == list(range(1, len(chunks) + 1))
        expected = root / 'text-workflow-input/answer.md'
        with expected.open('rb') as stream:
            at = 0
            for chunk in chunks:
                raw = stream.read(chunk['bytes']) if task == 'explanation' else ANALYSIS.encode('utf-8')
                assert raw and len(raw) == chunk['bytes']
                assert hashlib.sha256(raw).hexdigest() == chunk['sha256']
                at += len(raw)
                assert chunk['cumulativeBytes'] == at
            assert at == (3_500_000 if task == 'explanation' else len(ANALYSIS.encode('utf-8')))
            if task == 'explanation': assert not stream.read(1)
        complete = next(r for r in completed if r['task'] == task)
        assert complete['outputBytes'] == at and complete['chunks'] == len(chunks)
        assert complete['reportedSyntheticTokens'] == 29
    return dispatch, rows


def validate_start_gate(ready, gate, observation, process_id):
    assert ready['format'] == 'text-workflow-v058-ready' and gate['format'] == 'text-workflow-v058-start'
    assert gate['processId'] == ready['processId'] == observation['processId'] == process_id > 0
    assert gate['nonce'] == ready['nonce'] == observation['nonce'] and gate['operator'] == 'Sky'
    assert observation['foregroundProcessId'] == process_id and observation['ownWindowForegroundObserved'] is True
    assert ready['utcMs'] <= observation['utcMs']
    return observation['utcMs']


def canonical_subset(db, book_id, expected_full):
    source = iter(db.execute('SELECT body FROM blocks WHERE book_id=1 ORDER BY ordinal'))
    buffer = b''
    cursor = count = 0
    sha = hashlib.sha256()
    for ordinal, start, text in db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=? ORDER BY ordinal', [book_id]):
        raw = text.encode('utf-16-le')
        assert ordinal == count and start == cursor and raw
        while len(buffer) < len(raw):
            buffer += next(source)[0].encode('utf-16-le')
        assert buffer[:len(raw)] == raw
        buffer = buffer[len(raw):]
        cursor += len(raw) // 2
        count += 1
        sha.update(text.encode('utf-8'))
    assert count > 0 and (cursor == 20_000_000 if expected_full else 0 < cursor < 20_000_000)
    return {'units': cursor, 'blocks': count, 'sha256Utf8': sha.hexdigest()}


def source_selection(db, book, start, end):
    assert 0 <= start < end <= 20_000_000 and end - start <= 32768
    pieces = []
    for at, body in db.execute('SELECT start,body FROM blocks WHERE book_id=? AND start<? ORDER BY ordinal', [book, end]):
        raw = body.encode('utf-16-le')
        if at + len(raw) // 2 > start:
            pieces.append(raw[max(0, start-at)*2:min(len(raw), (end-at)*2)])
    return b''.join(pieces).decode('utf-16-le')


def audit_database(root, report, dispatch, database_path=None):
    path = regular_path(database_path or root / 'reader.sqlite')
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA query_only=ON')
        db.execute('PRAGMA cache_size=-4096')
        assert db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        extra = db.execute('SELECT * FROM books WHERE id>10000 ORDER BY id').fetchall()
        assert len(extra) == 2
        assert [r['id'] for r in extra] == [report['cancelledBookId'], report['recoveredBookId']]
        assert [r['state'] for r in extra] == ['cancelled', 'ready']
        canonical = []
        for index, book in enumerate(extra):
            original = regular_path(Path(book['path']))
            assert original.parent == (root / 'originals').resolve() and original.stat().st_size == 56_800_000
            assert digest(original) == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
            canonical.append(canonical_subset(db, book['id'], index == 1))
            assert book['units'] == canonical[-1]['units'] and book['blocks'] == canonical[-1]['blocks']
        book = extra[-1]['id']
        history = db.execute('SELECT * FROM ai_explanations WHERE id>1000').fetchall()
        assert len(history) == 1
        answer = history[0]
        assert answer['book_id'] == book and answer['status'] == 'complete'
        assert len(answer['content']) == 3_500_000 and hashlib.sha256(answer['content'].encode('utf-8')).hexdigest() == expected_answer_sha()
        assert answer['usage'] == 29 and answer['attempts'] == 1
        selected = source_selection(db, book, answer['start'], answer['end'])
        assert selected == answer['source'] and '\n\n' in selected
        sent = json.loads(dispatch[0]['messages'][-1]['content'])
        assert sent['选文'] == selected and sent['来源'] == f"书籍 {book} [{answer['start']}, {answer['end']})"
        quote = db.execute('SELECT start,end,body FROM quotes WHERE book_id=?', [book]).fetchall()
        assert len(quote) == 1 and tuple(quote[0]) == (answer['start'], answer['end'], selected)
        usage = db.execute('SELECT * FROM ai_usage_attempts ORDER BY id').fetchall()
        assert len(usage) == 2 and {r['task'] for r in usage} == {'explanation', 'analysis'}
        for row in usage:
            assert row['book_id'] == book and row['state'] == 'complete'
            assert row['profile_id'] == 'text-workflow-v2' and row['model'] == 'synthetic-memory-v2'
            assert row['reported_total'] == 29 and row['attempt'] == 1
            assert row['output_bytes'] == (3_500_000 if row['task'] == 'explanation' else len(ANALYSIS.encode('utf-8')))
        job = db.execute('SELECT * FROM analysis_jobs').fetchall()
        assert len(job) == 1 and job[0]['id'] == report['analysisJobId']
        assert job[0]['book_id'] == book and job[0]['status'] == 'paused' and job[0]['prepared'] == 1
        assert job[0]['mode'] == 'full' and job[0]['total_segments'] > 1
        states = dict(db.execute('SELECT status,count(*) FROM analysis_segments GROUP BY status').fetchall())
        assert states.get('complete') == 1 and states.get('pending', 0) == job[0]['total_segments'] - 1
        assert set(states) <= {'complete', 'pending'}
        outputs = db.execute('SELECT * FROM analysis_outputs').fetchall()
        assert len(outputs) == 1 and outputs[0]['status'] == 'complete' and outputs[0]['content'] == ANALYSIS
        assert db.execute('SELECT count(*) FROM analysis_facts').fetchone()[0] == 0
        assert db.execute('SELECT count(*) FROM api_profiles').fetchone()[0] == 1
        assert not db.execute('SELECT 1 FROM ideas UNION ALL SELECT 1 FROM reading_marks UNION ALL SELECT 1 FROM reports').fetchall()
        profile = db.execute('SELECT config FROM api_profiles').fetchone()[0]
        assert json.loads(profile)['id'] == 'text-workflow-v2'
        return {'extraCanonical': canonical, 'extraBookIds': [r['id'] for r in extra],
                'explanationId': answer['id'], 'selection': [answer['start'], answer['end']],
                'syntheticLedgerRows': len(usage), 'analysisJobId': job[0]['id'],
                'analysisSegmentStates': states, 'originalHistoryIds1Through1000RequireSeparateExactAudit': True}


def audit_workflow(root, marker, phase_map, samples, process_id):
    validate_input(root, marker)
    report = load(root / 'text-workflow-probe.json')
    raw = [json.loads(line) for line in (root / 'text-workflow-events.jsonl').read_text(encoding='utf-8').splitlines()]
    assert raw == report['events']
    validate_events(report, phase_map, samples, process_id)
    ready, gate = load(root / 'text-workflow-ready.json'), load(root / 'text-workflow-start.json')
    observation = load(root / 'text-workflow-start-observation.json')
    started = validate_start_gate(ready, gate, observation, process_id)
    assert started <= phase_map['shelf-start']['utcMs']
    for name in ['stream-selection', 'stream-paged-font', 'long-answer-tail', 'analysis-reading']:
        proof = report['screenshot-' + name]
        assert proof['file'] == f'workflow-{name}.png'
        path = regular_path(root / proof['file'])
        assert digest(path) == proof['sha256'] and path.stat().st_size == proof['bytes'] > 1000
        with path.open('rb') as stream: assert stream.read(8) == b'\x89PNG\r\n\x1a\n'
    dispatch, transport = audit_transport(root)
    for task, names in [('explanation', ['stream-reading-start', *[f'stream-page-{n}' for n in range(4)], 'stream-font-change']),
                        ('analysis', ['analysis-reading-start', 'analysis-reading-page'])]:
        start = next(row['utcMs'] for row in transport if row['event'] == 'dispatch' and row['task'] == task)
        end = next(row['utcMs'] for row in transport if row['event'] == 'complete' and row['task'] == task)
        chunks = [row for row in transport if row['event'] == 'chunk' and row['task'] == task]
        for name in names:
            event = next(row for row in raw if row['name'] == name)
            assert start <= event['observationUtcMs'] < end
            assert event['chunks'] == sum(row['utcMs'] <= event['observationUtcMs'] for row in chunks)
    database = audit_database(root, report, dispatch)
    assert audit_database(root, report, dispatch, root / 'text-workflow-post.sqlite') == database
    dynamic = ['text-workflow-ready.json', 'text-workflow-start.json',
               'text-workflow-start-observation.json', 'text-workflow-events.jsonl',
               'text-workflow-transport.jsonl', 'text-workflow-probe.json',
               'text-workflow-post.sqlite', *[f'workflow-{n}.png' for n in
               ['stream-selection','stream-paged-font','long-answer-tail','analysis-reading']]]
    return {'workflowRevision': 2, 'rawEvents': len(raw), 'transportRecords': len(transport),
            'realNetworkRequests': 0, 'syntheticLogicalRequests': 2,
            'controlledAnswerUtf8Bytes': 3_500_000, 'foregroundPidObservations': len(raw) + 1,
            'foregroundObservationIsFiniteNotContinuousVisibilityProof': True,
            'physicalOsInputOrOrdinaryLatencyClaimed': False, 'pngsRequireSeparateVisualReview': True,
            'sql': database, 'dynamicEvidenceSha256': {name:digest(root/name) for name in dynamic}}
