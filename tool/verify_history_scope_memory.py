"""Audit the dedicated complete-app Release summary and protected-history workload."""
import argparse
import hashlib
import json
import sqlite3
from contextlib import closing
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v048-history')
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
history = json.loads((root / 'history-scope-probe.json').read_text(encoding='utf-8'))
probe = json.loads((root / 'summary-follow-up-probe.json').read_text(encoding='utf-8'))
process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
before = json.loads((root / 'original-before.json').read_text(encoding='utf-8'))
assert r['verified'] and r['summaryFollowUpVerified'] and r['libraryClosedBeforeReport']
assert r['historyVisibilityVerified'] and r['input']['historyVisibility']
assert not r['historyMarkdownVerified'] and not r['encryptedBackupVerified']
assert r['attemptedRequests'] == 0 and r['input']['summaryOnly'] and r['input']['cycles'] == 4
assert not r['screenshotsCaptured'] and process['observedChildren'] == 0
assert not (root / 'error.txt').exists()
assert probe['verified'] and probe['synthetic'] and probe['realApiRequests'] == 0
assert probe['syntheticStreamRequests'] == 5 and probe['cycles'] == 4
assert probe['sourceUnits'] == 20000000 and probe['sourceBytes'] == 56800000
assert probe['sourceSha256'] == before['sha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
assert probe['originalsPreserved'] and probe['draftSelectionPreserved'] and probe['boundedHistoryRows'] == 20
assert probe['seededHistoryRows'] == 1000 and probe['finalSummaryRows'] == 1005
assert len(set(probe['children'])) == len(set(probe['edits'])) == 4
with (root / 'originals/probe.txt').open('rb') as stream:
    assert hashlib.file_digest(stream, 'sha256').hexdigest() == before['sha256']
with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA cache_size=-4096')
    assert tuple(db.execute('PRAGMA user_version').fetchone()) == (26,)
    assert tuple(db.execute('PRAGMA quick_check').fetchone()) == ('ok',)
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 1
    assert db.execute('SELECT count(*) FROM idea_runs').fetchone()[0] == 1006
    assert db.execute('SELECT count(*) FROM idea_summary_edits').fetchone()[0] == 4
    assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()[0] == 5
    assert [row[0] for row in db.execute('SELECT task FROM ai_usage_attempts ORDER BY id')] == [
        'ideaSummary', 'ideaDiscussion', 'ideaDiscussion', 'ideaDiscussion', 'ideaDiscussion']
    digest, offset, ordinal = hashlib.sha256(), 0, 0
    for n, start, body in db.execute('SELECT ordinal,start,body FROM blocks ORDER BY ordinal'):
        assert n == ordinal and start == offset
        digest.update(body.encode('utf-8'))
        offset += len(body.encode('utf-16-le')) // 2
        ordinal += 1
    assert offset == 20000000 and digest.hexdigest() == before['sha256']
    parent = dict(db.execute('SELECT * FROM idea_runs WHERE id=?', (probe['rootId'],)).fetchone())
    original_notes = json.loads(parent['snapshot'])['notes']
    assert sum(len(n['body'].encode('utf-16-le')) // 2 for n in original_notes) == probe['rawContextUnits']
    for n in original_notes:
        assert db.execute('SELECT body FROM ideas WHERE id=?', (n['id'],)).fetchone()[0] == n['body']
    for child_id, edit_id in zip(probe['children'], probe['edits']):
        child = dict(db.execute('SELECT * FROM idea_runs WHERE id=?', (child_id,)).fetchone())
        assert child['parent_id'] == parent['id'] and child['status'] == 'complete'
        snapshot = json.loads(child['snapshot'])
        assert snapshot['notes'] == original_notes and snapshot['context'][0] == parent['id']
        assert len(snapshot['context']) <= 12
        edit = dict(db.execute('SELECT * FROM idea_summary_edits WHERE id=?', (edit_id,)).fetchone())
        assert edit['run_id'] == parent['id']
        assert snapshot['summaryEdit'] == {'id': edit_id, 'run': parent['id'],
                                           'body': edit['body'], 'created': edit['created']}
        parent = child
    draft = json.loads(db.execute("SELECT body FROM idea_drafts WHERE name='summary:1'").fetchone()[0])
    assert draft == {'format': 'bandu-summary-reply-v1', 'text': '', 'parent': parent['id'], 'edit': None}
phases = r['phases']
names = [s['name'] for s in phases]
assert len(names) == len(set(names)) == 25 and names[-1] == 'summary-follow-shelf-idle'
for cycle in range(4):
    for action in ['page-open', 'draft-ready', 'answer-ready', 'page-closed']:
        assert names.count(f'summary-follow-{action}-{cycle}') == 1
    closed = next(s for s in phases if s['name'] == f'summary-follow-page-closed-{cycle}')
    assert closed['summaryHistoryPages'] == closed['summaryEditorPages'] == 0
assert phases[-1]['readerSurfaces'] == phases[-1]['summaryHistoryPages'] == 0
for action in ['folded', 'warning', 'revealed', 'refolded', 'closed']:
    assert names.count('history-scope-' + action) == 1
assert history['verified'] and history['synthetic'] and history['realApiRequests'] == 0
assert history['generationAttempts'] == history['vaultReads'] == 0
assert history['usageAttemptsBeforeAndAfter'] == 5
for flag in ['defaultFolded', 'explicitReveal', 'reuseStillBlocked', 'scopeRevisionRevokedReveal', 'originalRecordsPreserved', 'readCheckBeforeReturningToReader']:
    assert history[flag]
with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    db.row_factory = sqlite3.Row
    assert db.execute('SELECT count(*) FROM ideas').fetchone()[0] == 4
    assert db.execute('SELECT count(*) FROM ai_explanations').fetchone()[0] == 1
    old = dict(db.execute('SELECT * FROM idea_runs WHERE id=?', (history['runId'],)).fetchone())
    note = dict(db.execute('SELECT * FROM ideas WHERE id=?', (history['ideaId'],)).fetchone())
    assert old['idea_id'] == note['id'] and note['explanation_id'] == history['originId']
    assert old['kind'] == 'discussion' and old['status'] == 'complete' and old['content']
    assert json.loads(old['snapshot'])['notes'][0]['body'] == note['body']
    final_ranges = [tuple(x) for x in db.execute('SELECT start,end FROM read_ranges WHERE book_id=1')]
    for interval in history['rangesBeforeAndAfter']:
        assert any(start <= interval['start'] and end >= interval['end'] for start, end in final_ranges)
result = {'verified': True, 'completeAppRelease': True, 'phases': len(phases),
          'workload': 'one 20-million-UTF16-unit book, 1000 summary records and four local synthetic follow-up/draft cycles plus protected old-history reveal/revoke; distinct from the 0.44 full workload',
          'sourceUnits': 20000000, 'sourceBytes': 56800000, 'rawContextUnits': probe['rawContextUnits'],
          'summaryRows': 1005, 'historyPageRows': 20, 'cycles': 4,
          'protectedHistoryVerified': True, 'historyPaidRequests': 0,
          'branchManualInputsAndDraftsVerified': True, 'originalSourceVerified': True,
          'syntheticStreamRequests': 5, 'realApiRequests': 0,
          'osPeakWorkingSetMiB': process['osPeakWorkingSetMiB'],
          'osPeakPrivateCommitMiB': process['osPeakPrivateCommitMiB'],
          'private250MiBTargetMet': process['osPeakPrivateCommitMiB'] <= 250,
          'observedChildren': 0,
          'limits': 'Hidden warm-up frames and callback actions; no forced GC. Not PDF-export memory, physical gestures, GPU FPS, Android PSS or long-duration validation.'}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
