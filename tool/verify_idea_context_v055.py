"""Independently audit the sealed synthetic complete-app Release workload."""
import argparse
from contextlib import closing
import csv
import hashlib
import json
from pathlib import Path
import re
import sqlite3

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--sealed', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v055-contexts')
assert not a.output.exists()
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
probe = json.loads((root / 'idea-context-probe.json').read_text(encoding='utf-8'))
counters = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
seal = json.loads(a.sealed.read_text(encoding='utf-8-sig'))
assert report['verified'] and report['ideaContextsVerified'] and report['libraryClosedBeforeReport']
assert report['input']['ideaContextsOnly'] and not report['historyMarkdownVerified']
assert not report['screenshotsCaptured'] and report['attemptedRequests'] == 0
assert not (root / 'error.txt').exists()
assert probe['verified'] and probe['sourceUnits'] == 20000000 and probe['sourceBytes'] == 56800000
assert probe['sourceSha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
assert probe['cycles'] == 4 and probe['syntheticStreamRequests'] == 8 and probe['realApiRequests'] == 0
assert probe['initialAttachmentCount'] == 160 and probe['editedAttachmentCounts'] == [7, 6, 5, 4]
assert probe['draftContextPreserved'] and probe['originalsPreserved'] and probe['usageOwner'] == 1
if report['input'].get('scopePolicy') == 'closed-book-saved-position-v2':
    bookmarks = probe['dispatchBookmarks']
    assert len(bookmarks) == 8
    assert all(set(bookmarks_at_dispatch) == {str(book) for book in probe['books']}
               and all(position >= 240 for position in bookmarks_at_dispatch.values())
               for bookmarks_at_dispatch in bookmarks)
live_policy = report['input'].get('scopePolicy') == 'per-book-live-or-saved-position-v3'
if live_policy:
    assert probe['liveBookId'] == 1 and len(probe['dispatchBookmarks']) == len(probe['dispatchVisibleRanges']) == 8
    for positions, ranges in zip(probe['dispatchBookmarks'], probe['dispatchVisibleRanges'], strict=True):
        assert set(positions) == {str(book) for book in probe['books']}
        assert positions[str(probe['books'][1])] >= 240
        assert ranges and all(0 <= start < stop <= 20000000 for start, stop in ranges)
assert seal['sourceAndBinariesVerified'] and Path(seal['library']).resolve() == root
assert len(seal['files']) >= 265
for name, digest in seal['files'].items():
    binary_prefix = 'build/windows/x64/runner/Release/'
    location = root / ('binaries/' + name.removeprefix(binary_prefix)
                       if name.startswith(binary_prefix) else 'sources/' + name)
    assert location.is_file(), name
    with location.open('rb') as stream:
        assert hashlib.file_digest(stream, 'sha256').hexdigest() == digest, name
with (root / 'originals/probe.txt').open('rb') as stream:
    assert hashlib.file_digest(stream, 'sha256').hexdigest() == probe['sourceSha256']

def units(text):
    return len(text.encode('utf-16-le')) // 2

with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA cache_size=-4096')
    assert db.execute('PRAGMA user_version').fetchone()[0] == 29
    assert db.execute('PRAGMA quick_check').fetchone()[0] == 'ok'
    assert db.execute('PRAGMA foreign_key_check').fetchall() == []
    assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 2
    assert db.execute('SELECT count(*) FROM ideas').fetchone()[0] == 20
    assert db.execute('SELECT count(*) FROM idea_runs').fetchone()[0] == 8
    assert db.execute('SELECT count(*) FROM idea_revisions').fetchone()[0] == 4
    assert db.execute('SELECT body FROM idea_drafts WHERE name=?', ('new:1:0',)).fetchone()[0] == ''
    digest, end, ordinal = hashlib.sha256(), 0, 0
    for row in db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'):
        assert row['ordinal'] == ordinal and row['start'] == end
        digest.update(row['body'].encode('utf-8'))
        end += units(row['body']); ordinal += 1
    assert end == 20000000 and digest.hexdigest() == probe['sourceSha256']

    def source_text(book, begin, end):
        if begin == end:
            return ''
        row = db.execute('SELECT start,body FROM blocks WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1', (book, begin)).fetchone()
        encoded = row['body'].encode('utf-16-le')
        start, stop = begin - row['start'], end - row['start']
        assert 0 <= start < stop <= len(encoded) // 2
        return encoded[start * 2:stop * 2].decode('utf-16-le')

    def validate_context(item, book):
        assert item['book'] == book and re.fullmatch('[a-f0-9]{32}', item['key'])
        assert item['kind'] in ['original', 'ai'] and 0 < units(item['text']) <= 8000
        assert item['filterVersion'] == ''
        source = source_text(book, item['start'], item['end'])
        assert hashlib.sha256(source.encode('utf-8')).hexdigest() == item['sourceHash']
        if item['kind'] == 'original':
            assert item['text'] == source and 'explanation' not in item
        else:
            origin = db.execute('SELECT book_id,start,end,source FROM ai_explanations WHERE id=?', (item['explanation'],)).fetchone()
            assert tuple(origin) == (book, item['start'], item['end'], source)

    first_note = probe['notes'][0]
    revisions = db.execute('SELECT context FROM idea_revisions WHERE idea_id=? ORDER BY id', (first_note,)).fetchall()
    for revision, expected in zip(revisions, [8, 7, 6, 5], strict=True):
        contexts = json.loads(revision['context'])['attachments']
        assert len(contexts) == expected
        for context in contexts:
            validate_context(context, 1)
    rows = db.execute('SELECT * FROM idea_runs ORDER BY id').fetchall()
    assert [row['id'] for row in rows] == probe['runs']
    for index, row in enumerate(rows):
        snapshot = json.loads(row['snapshot'])
        assert row['status'] == 'complete' and row['book_id'] == 1 and row['kind'] == 'summary'
        assert snapshot['crossBook'] and snapshot['ids'] == probe['notes']
        assert {book['book'] for book in snapshot['sourceBooks']} == set(probe['books'])
        assert all(book['settings']['strict'] and book['filterVersion'] == '' for book in snapshot['sourceBooks'])
        if live_policy:
            assert all(not book['settings']['historicalRead'] for book in snapshot['sourceBooks'])
        notes = snapshot['notes']
        assert len(notes) == 20 and len(notes[0]['attachments']) == 7 - index // 2
        keys, budget = set(), 0
        for note in notes:
            assert note['book'] in probe['books']
            budget += units(note['body']) + units(note['title']) + units(note['excerpt'])
            for item in note['attachments']:
                assert item['key'] not in keys
                keys.add(item['key']); budget += units(item['text'])
                validate_context(item, note['book'])
                if live_policy and item['end'] > probe['dispatchBookmarks'][index][str(note['book'])]:
                    assert note['book'] == probe['liveBookId']
                    cursor = item['start']
                    for start, stop in sorted(probe['dispatchVisibleRanges'][index]):
                        start, stop = max(start, item['start']), min(stop, item['end'])
                        if stop <= cursor:
                            continue
                        if start > cursor:
                            assert not source_text(note['book'], cursor, start).strip()
                        cursor = max(cursor, stop)
                    if cursor < item['end']:
                        assert not source_text(note['book'], cursor, item['end']).strip()
        assert 0 < budget <= 24000
        if index % 2:
            assert row['parent_id'] == rows[index - 1]['id']
            assert snapshot['notes'] == json.loads(rows[index - 1]['snapshot'])['notes']
        else:
            assert row['parent_id'] is None
    attempts = db.execute('SELECT book_id,task FROM ai_usage_attempts ORDER BY id').fetchall()
    assert [tuple(row) for row in attempts] == [(1, task) for _ in range(4) for task in ['ideaSummary', 'ideaDiscussion']]

names = [phase['name'] for phase in report['phases']]
assert len(names) == len(set(names)) == 36 and names[-1] == 'contexts-shelf-idle'
for cycle in range(4):
    for action in ['compose-edited', 'draft-closed', 'editor-open', 'editor-saved', 'summary-streaming', 'summary-history', 'follow-up-ready', 'history-closed']:
        assert f'contexts-{action}-{cycle}' in names
    closed = next(phase for phase in report['phases'] if phase['name'] == f'contexts-history-closed-{cycle}')
    assert closed['ideaEditorPages'] == closed['summaryHistoryPages'] == 0
assert report['phases'][-1]['readerSurfaces'] == 0
assert counters['observedChildren'] == 0
with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
    samples = list(csv.DictReader(stream))
assert len(samples) == counters['samples'] and len(samples) > 100
metrics = {}
for column, key in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'), ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
    value = max(int(row[column]) for row in samples) / 1048576
    assert abs(counters[key] - value) < .0001, key
    metrics[key] = value
result = {'verified': True, 'root': str(root), 'sourceUnits': 20000000,
          'sourceAndBinaryFiles': len(seal['files']), 'notes': 20, 'initialAttachments': 160,
          'cycles': 4, 'syntheticRequests': 8, 'realApiRequests': 0,
          'canonicalSourcesAndFrozenInputsVerified': True, 'phases': len(names),
          'perBookLiveOrSavedBoundaryChecked': live_policy,
          'samples': len(samples), 'metrics': metrics,
          'private250MiBTargetMet': metrics['osPeakPrivateCommitMiB'] <= 250,
          'limits': 'Hidden warm-up frames and callback navigation; no forced GC, trimming, foreground FPS, GPU, Android PSS or long-duration claim.'}
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
