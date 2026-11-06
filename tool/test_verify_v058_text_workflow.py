import copy
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

from verify_v058_text_memory import expected_phases, validate_os_sample_binding
from verify_v058_text_workflow import (
    WORKFLOW_NAMES, TAIL, ANALYSIS, expected_answer_sha,
    validate_events, audit_transport, canonical_subset, source_selection, validate_start_gate,
)


def valid_report():
    events = []
    for n, name in enumerate(WORKFLOW_NAMES):
        events.append({'sequence': n, 'name': name, 'utcMs': 1700000000000 + n*3000,
                       'observationUtcMs': 1700000000000 + n*3000 - 2000,
                       'processId': 1234, 'foregroundProcessId': 1234,
                       'foregroundThreadId': 77, 'foregroundWindow': 99,
                       'ownWindowForegroundObserved': True})
    by = {e['name']: e for e in events}
    by['copy-cancelled'].update(status='paused', bookId=None, sourceBytesRead=1048576)
    by['index-cancelled'].update(status='paused', lastProgress={'blocks': 64, 'units': 300000})
    by['import-recovered'].update(status='imported', bookId=10002)
    for name in ['cross-paragraph-selection','stream-reading-start','stream-font-change',
                 'analysis-reading-start','analysis-reading-page']:
        by[name].update(bookId=10002,ranges=[[0,200]])
    by['cross-paragraph-selection']['pointerEvents'] = 15
    by['stream-reading-start']['chunks'] = 1
    pages = []
    for n in range(4):
        row = {'step': n, 'bookId': 10002, 'mode': 'paged', 'fontSize': 20,
               'chunks': 1 if n == 0 else 8, 'ranges': [[(n+1)*200, (n+2)*200]]}
        pages.append(row)
        by[f'stream-page-{n}'].update(row, complete=False)
    by['stream-font-change'].update(fontSize=22, chunks=8, complete=False)
    by['long-answer-complete']['outputBytes'] = 3500000
    by['long-answer-tail']['extentAfter'] = 0
    by['analysis-reading-start'].update(jobId=1, ranges=[[1000,1200]], mountedLongAnswerUnits=3500000)
    by['analysis-reading-page'].update(jobId=1, ranges=[[1200,1400]], complete=False, mountedLongAnswerUnits=3500000)
    report = {'format': 'text-workflow-v058-r2', 'synthetic': True,
              'verified': True, 'realNetworkRequests': 0, 'expectedSyntheticRequests': 2,
              'syntheticFactories': 2, 'syntheticDispatches': 2, 'processId': 1234,
              'forcedGc': False, 'cacheTrimmed': False, 'events': events,
              'recoveredBookId': 10002, 'cancelledBookId': 10001,
              'pageObservations': pages, 'analysisJobId': 1,
              'longAnswerScroll': [{'pixels': n*100, 'extentAfter': 0 if n == 11 else 100} for n in range(12)],
              'longAnswerTail': {'text': TAIL, 'dataUnits': 3500000,
                                 'dataSha256': expected_answer_sha(),
                                 'tailRect': [10,100,200,120], 'viewportRect': [0,0,300,300]}}
    phases = {'workflow-'+e['name']: {'utcMs': e['utcMs']-20} for e in events}
    samples = [{'utcMs': e['utcMs']} for e in events]
    return report, phases, samples


class WorkflowAuditTests(unittest.TestCase):
    def test_os_samples_bind_exact_launched_pid_time_and_nonnegative_actual_counters(self):
        launch={'processId':42,'prelaunchUtcMs':1000,'processObservedUtcMs':1100,'completedUtcMs':2000}
        row={'pid':42,'ms':50,'utcMs':1200,'workingSetBytes':20,'privateCommitBytes':30,
             'osPeakWorkingSetBytes':25,'osPeakPrivateCommitBytes':35,'observedChildren':0}
        validate_os_sample_binding([row],launch)
        for mutation in [{'pid':41},{'utcMs':999},{'utcMs':2100},{'ms':-1},
                         {'workingSetBytes':0},{'privateCommitBytes':-1},
                         {'osPeakWorkingSetBytes':19},{'osPeakPrivateCommitBytes':29},
                         {'observedChildren':1}]:
            with self.assertRaises(AssertionError):validate_os_sample_binding([{**row,**mutation}],launch)

    def test_start_gate_requires_fresh_same_pid_nonce_real_foreground_and_clock_order(self):
        ready = {'format':'text-workflow-v058-ready','processId':1234,'nonce':'1234-fresh','utcMs':1000}
        gate = {'format':'text-workflow-v058-start','processId':1234,'nonce':'1234-fresh','operator':'Sky'}
        observed = {'processId':1234,'nonce':'1234-fresh','foregroundProcessId':1234,'ownWindowForegroundObserved':True,'utcMs':1100}
        self.assertEqual(validate_start_gate(ready,gate,observed,1234),1100)
        for change in [{'nonce':'old-run'}, {'processId':42}, {'operator':'unknown'}]:
            wrong = {**gate, **change}
            with self.assertRaises(AssertionError): validate_start_gate(ready,wrong,observed,1234)
        for change in [{'foregroundProcessId':42}, {'ownWindowForegroundObserved':False}, {'utcMs':999}]:
            with self.assertRaises(AssertionError): validate_start_gate(ready,gate,{**observed,**change},1234)

    def test_retains_legacy_353_phases_and_requires_all_17_additional_phases(self):
        self.assertEqual(len(expected_phases()), 353)
        self.assertEqual(expected_phases(True)[:353], expected_phases())
        self.assertEqual(expected_phases(True)[353:], ['workflow-'+n for n in WORKFLOW_NAMES])
        report, phases, samples = valid_report()
        validate_events(report, phases, samples, 1234)

    def test_verified_flag_cannot_replace_missing_reordered_or_duplicate_stages(self):
        for mutate in [lambda r: r['events'].pop(),
                       lambda r: r['events'].reverse(),
                       lambda r: r['events'][2].update(name=r['events'][1]['name'])]:
            report, phases, samples = valid_report()
            mutate(report)
            with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)

    def test_true_foreground_flag_cannot_hide_wrong_pid_or_failed_native_query(self):
        for change in [{'foregroundProcessId': 4321}, {'foregroundThreadId': 0},
                       {'foregroundWindow': 0}, {'processId': 42}]:
            report, phases, samples = valid_report()
            report['events'][7].update(change)
            with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)

    def test_stale_os_samples_or_phase_timestamps_cannot_qualify(self):
        report, phases, samples = valid_report()
        with self.assertRaises(AssertionError): validate_events(report, phases, [{'utcMs': 1}], 1234)
        phases['workflow-stream-page-0']['utcMs'] -= 2000
        with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)

    def test_zero_network_is_not_zero_synthetic_logical_work(self):
        report, phases, samples = valid_report()
        for field in ['syntheticFactories', 'syntheticDispatches']:
            bad = copy.deepcopy(report)
            bad[field] = 0
            with self.assertRaises(AssertionError): validate_events(bad, phases, samples, 1234)

    def test_stream_must_advance_and_remain_running_during_real_reading(self):
        for name, change in [('stream-page-2', {'complete': True}),
                             ('stream-font-change', {'chunks': 1}),
                             ('stream-font-change', {'fontSize': 20}),
                             ('analysis-reading-page', {'complete': True})]:
            report, phases, samples = valid_report()
            next(e for e in report['events'] if e['name'] == name).update(change)
            with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)

    def test_page_callbacks_without_actual_canonical_movement_do_not_count(self):
        report, phases, samples = valid_report()
        report['pageObservations'][2]['ranges'] = report['pageObservations'][1]['ranges']
        with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)
        report, phases, samples = valid_report()
        next(e for e in report['events'] if e['name'] == 'analysis-reading-page')['ranges'] = [[1000,1200]]
        with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)

    def test_tail_boolean_does_not_replace_text_hash_real_scroll_and_viewport_geometry(self):
        for change in [{'text': 'not the tail'}, {'dataSha256': '0'*64},
                       {'dataUnits': 4068}, {'tailRect': [10,400,200,420]}]:
            report, phases, samples = valid_report()
            report['longAnswerTail'].update(change)
            with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)
        report, phases, samples = valid_report()
        report['longAnswerScroll'][-1]['extentAfter'] = 200
        with self.assertRaises(AssertionError): validate_events(report, phases, samples, 1234)

    def test_actual_sqlite_prefix_is_scalar_exact_and_rejects_altered_canonical_text(self):
        with sqlite3.connect(':memory:') as db:
            db.execute('CREATE TABLE blocks(book_id,ordinal,start,body)')
            db.executemany('INSERT INTO blocks VALUES(?,?,?,?)',
                           [(1,0,0,'甲🦊\n\n乙'), (10001,0,0,'甲🦊')])
            self.assertEqual(canonical_subset(db, 10001, False)['units'], 3)
            self.assertEqual(source_selection(db, 1, 1, 3), '🦊')
            db.execute("UPDATE blocks SET body='甲猫' WHERE book_id=10001")
            with self.assertRaises(AssertionError): canonical_subset(db, 10001, False)

    def test_actual_payload_chunks_are_rehashed_not_trusted_from_completion_flags(self):
        base = Path(__file__).resolve().parent.parent / 'artifacts'
        with tempfile.TemporaryDirectory(prefix='text-workflow-auditor-', dir=base) as temporary:
            root = Path(temporary).resolve()
            self.assertEqual(root.parent, base)
            (root/'text-workflow-input').mkdir()
            tail = b'\n\n' + TAIL.encode('ascii')
            unit = b'### Synthetic memory paragraph\n\n' + b'Offline original-reading workload. '*64 + b'\n\n'
            body = (unit*((3500000-len(tail))//len(unit)+1))[:3500000-len(tail)] + tail
            (root/'text-workflow-input/answer.md').write_bytes(body)
            rows = []
            def add(row): rows.append({'sequence': len(rows), 'utcMs': 1000+len(rows), **row})
            for task, data in [('explanation', body), ('analysis', ANALYSIS.encode())]:
                add({'event':'dispatch','task':task,'networkConnections':0})
                count = 0
                for n, start in enumerate(range(0,len(data),65536),1):
                    piece = data[start:start+65536]
                    count += len(piece)
                    add({'event':'chunk','task':task,'chunk':n,'bytes':len(piece),
                         'sha256':hashlib.sha256(piece).hexdigest(),'cumulativeBytes':count})
                add({'event':'complete','task':task,'networkConnections':0,
                     'chunks':n,'outputBytes':count,'reportedSyntheticTokens':29})
            path = root/'text-workflow-transport.jsonl'
            def save(): path.write_text('\n'.join(json.dumps(r) for r in rows)+'\n',encoding='utf-8')
            save()
            audit_transport(root)
            rows[2]['sha256'] = '0'*64
            save()
            with self.assertRaises(AssertionError): audit_transport(root)
            rows[2]['sha256'] = hashlib.sha256(body[65536:131072]).hexdigest()
            rows[-1]['outputBytes'] = 0
            save()
            with self.assertRaises(AssertionError): audit_transport(root)


if __name__ == '__main__':
    unittest.main()
