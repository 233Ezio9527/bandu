"""Prepare a fresh synthetic 10k shelf/20k chapter, 30-cycle full-app workload."""
import argparse
from contextlib import closing
import hashlib
import json
import re
from pathlib import Path
import sqlite3
import subprocess
import sys


parser = argparse.ArgumentParser()
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--workflow-v2', action='store_true', help='Fresh r2 import/stream/reading/analysis extension; actual OS foreground required')
args = parser.parse_args()
root = args.output.resolve()
owner = Path('D:/codex-toolchains/benchmarks').resolve()
seed = Path('D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954')
assert root.parent == owner and root.name.startswith('bandu-full-v058-')
if args.workflow_v2:
    match = re.search(r'-r([1-9][0-9]*)$', root.name)
    assert match and int(match[1]) >= 2, 'Workflow v2 requires a fresh append-only run number>=2'
assert not root.exists(), 'Use a fresh synthetic directory, never overwrite evidence'
project = Path(__file__).resolve().parent.parent
subprocess.run([sys.executable, str(project / 'tool/prepare_full_memory_probe.py'),
                '--output', str(root), '--synthetic-source', str(seed),
                '--v1-completion-ui', '--cycles', '30'], check=True, cwd=project)

with closing(sqlite3.connect(root / 'reader.sqlite')) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (12,)
    assert db.execute('SELECT COUNT(*) FROM books').fetchone() == (1000,)
    assert db.execute('SELECT units FROM books WHERE id=1').fetchone() == (20000000,)
    anchors = [0]
    next_anchor = 1000
    # Keep at most one canonical block in memory. Never split an astral scalar.
    for start, body in db.execute('SELECT start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'):
        raw = body.encode('utf-16-le')
        end = start + len(raw) // 2
        while next_anchor < 20000000 and next_anchor < end:
            if next_anchor >= start:
                at = (next_anchor - start) * 2
                unit = int.from_bytes(raw[at:at+2], 'little')
                value = next_anchor - (1 if 0xdc00 <= unit <= 0xdfff else 0)
                assert value > anchors[-1]
                anchors.append(value)
            next_anchor += 1000
    anchors.append(20000000)
    assert len(anchors) == 20001
    db.execute('DELETE FROM chapters WHERE book_id=1')
    db.executemany('INSERT INTO chapters VALUES(1,?,?,?, ?,?)',
                   [(i, f'合成压力分段 {i+1}', '', a, z)
                    for i, (a, z) in enumerate(zip(anchors, anchors[1:]))])
    tiny = '这是仅用于测量书架元数据的生成样本。\n'
    for book in range(1001, 10001):
        original = root / 'originals' / f'{book}.txt'
        original.write_text(tiny, encoding='utf-8', newline='')
        db.execute('INSERT INTO books VALUES(?,?,?,?,?,?,?)',
                   (book, f'书架样本 {book:05}', str(original), len(tiny), 1, 'ready', 'text'))
        db.execute('INSERT INTO blocks VALUES(?,?,?,?)', (book, 0, 0, tiny))
        db.execute('INSERT INTO book_library(book_id,sort_key) VALUES(?,?)', (book, book))
    db.commit()
    assert db.execute('SELECT COUNT(*) FROM books').fetchone() == (10000,)
    assert db.execute('SELECT COUNT(*) FROM chapters WHERE book_id=1').fetchone() == (20000,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    history_rows, history_chars = db.execute('SELECT COUNT(*),SUM(length(content)) FROM ai_explanations').fetchone()
    assert history_rows == 1000

with (root / 'reader.sqlite').open('rb') as stream:
    database_sha = hashlib.file_digest(stream, 'sha256').hexdigest()
marker_path = root / 'memory-probe-input.json'
marker = json.loads(marker_path.read_text(encoding='utf-8'))
marker.update(books=10000, mainChapters=20000, preparedDatabaseSha256=database_sha,
              historyCharacters=history_chars, pressureFixture=True,
              chapterMeaning='Synthetic independently cut bounded segments, not author chapter titles')
if args.workflow_v2:
    inputs = root / 'text-workflow-input'
    inputs.mkdir()
    answer = inputs / 'answer.md'
    # Fixed ASCII bytes keep native chunk UTF8 boundaries independent of the
    # allocator/file read buffer. This is a chosen stress population, not a
    # user-approved minimum response size or model output promise.
    tail = b'\n\nTEXT-WORKFLOW-V058-LONG-ANSWER-END\n'
    unit = b'### Synthetic memory paragraph\n\n' + b'Offline original-reading workload. ' * 64 + b'\n\n'
    target = 3_500_000 - len(tail)
    with answer.open('xb') as stream:
        remaining = target
        while remaining:
            piece = unit[:remaining]
            stream.write(piece)
            remaining -= len(piece)
        stream.write(tail)
    assert answer.stat().st_size == 3_500_000
    with answer.open('rb') as stream:
        answer_sha = hashlib.file_digest(stream, 'sha256').hexdigest()
    workflow = {'format': 'text-workflow-input-v058-r2', 'synthetic': True,
                'realNetworkRequests': 0, 'expectedSyntheticRequests': 2,
                'answer': {'file': 'answer.md', 'bytes': 3_500_000, 'sha256': answer_sha,
                           'tail': tail.decode('ascii')},
                'source': {'relative': 'originals/probe.txt', 'bytes': 56_800_000,
                           'units': 20_000_000,
                           'sha256': '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'},
                'copyCancelAtLeastBytes': 1_048_576, 'indexCancelAtLeastBlocks': 64,
                'preservedBaseBooks': 10000, 'preservedBaseHistoryRows': 1000,
                'expectedExtraBooks': 2, 'expectedExplanationRows': 1,
                'expectedAnalysisJobs': 1, 'expectedAnalysisCompletedPackets': 1,
                'requireOsForeground': True,
                'inputMethod': 'Production callbacks plus Flutter framework mouse drag, not physical OS gestures'}
    workflow_path = root / 'text-workflow-input.json'
    workflow_path.write_text(json.dumps(workflow, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    marker.update(textWorkflowRevision=2, expectedSyntheticRequests=2,
                  requireOsForeground=True,
                  textWorkflowInputSha256=hashlib.sha256(workflow_path.read_bytes()).hexdigest())
marker_path.write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(marker, ensure_ascii=True))
