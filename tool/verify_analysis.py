"""Independently audit the owned native analysis fixture and portable archive."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import struct
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('analysis-v025-')
report = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
assert report['schema'] == 17 and report['realApiCalls'] == 0
original = root / 'originals/book.txt'
assert hashlib.sha256(original.read_bytes()).hexdigest() == report['sourceHash']


def header(stream):
    raw = stream.read(4)
    assert len(raw) == 4
    count = struct.unpack('<I', raw)[0]
    assert 2 <= count <= 8192
    return json.loads(stream.read(count))


with tempfile.TemporaryDirectory(prefix='analysis-audit-', dir=root) as temporary:
    temporary = Path(temporary).resolve()
    assert temporary.is_relative_to(root)
    snapshot = temporary / 'reader.sqlite'
    archives = list((root / 'backup-work').glob('*.bandu'))
    assert len(archives) == 1
    records = {}
    with archives[0].open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'
        metadata = header(stream)
        assert metadata['schema'] == 17 and metadata['secrets'] is False and metadata['books'] == 1
        while True:
            entry = header(stream)
            if 'end' in entry:
                assert entry['end'] == len(records) == 2 and not stream.read(1)
                break
            name, remaining = entry['name'], entry['length']
            assert name not in records and name in ('reader.sqlite', 'originals/1.txt')
            assert type(remaining) is int and 0 <= remaining <= 100 * 1024 * 1024
            digest = hashlib.sha256()
            target = snapshot.open('xb') if name == 'reader.sqlite' else None
            try:
                while remaining:
                    data = stream.read(min(65536, remaining))
                    assert data
                    digest.update(data)
                    remaining -= len(data)
                    if target:
                        target.write(data)
            finally:
                if target:
                    target.close()
            assert digest.hexdigest() == entry['sha256']
            if name != 'reader.sqlite':
                assert digest.hexdigest() == report['sourceHash']
            records[name] = entry
    restored = list((root / 'restored-libraries').glob('restore-*/reader.sqlite'))
    assert len(restored) == 1
    databases = [sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)
                 for file in (root / 'reader.sqlite', snapshot, restored[0])]
    compared = 0
    try:
        for db in databases:
            assert db.execute('PRAGMA user_version').fetchone() == (17,)
            assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
            assert not db.execute('PRAGMA foreign_key_check').fetchall()
            canonical = ''.join(row[0] for row in db.execute('SELECT body FROM blocks WHERE book_id=1 ORDER BY ordinal'))
            raw = canonical.encode('utf-16-le')
            assert canonical.encode('utf-8') == original.read_bytes()
            job = db.execute('SELECT id,status,prepared,token_limit,total_segments,source_json FROM analysis_jobs').fetchone()
            assert job[1:4] == ('complete', 1, 0)
            total = job[4]
            assert total == report['progress']['total'] == report['progress']['complete'] == len(report['mockCalls'])
            assert json.loads(job[5])['canonicalSha256Utf8'] == report['sourceHash']
            segments = db.execute('SELECT id,start,end,source_hash,status FROM analysis_segments ORDER BY ordinal').fetchall()
            assert len(segments) == total and all(row[4] == 'complete' for row in segments)
            position = 0
            for segment, call in zip(segments, report['mockCalls']):
                identifier, start, end, digest, _ = segment
                assert start == position and start < end <= len(raw) // 2
                text = raw[start * 2:end * 2].decode('utf-16-le')
                assert hashlib.sha256(text.encode('utf-8')).hexdigest() == digest
                assert call == {'model': 'native-analysis', 'packet': f'p-{start}-{end}', 'input': text}
                outputs = db.execute('SELECT source_json,status,content,summary FROM analysis_outputs WHERE segment_id=? ORDER BY id', (identifier,)).fetchall()
                assert outputs[-1][1] == 'complete'
                for source_json, state, content, summary in outputs:
                    source = json.loads(source_json)
                    assert source == {'bookId': 1, 'start': start, 'end': end, 'text': text, 'hidden': []}
                    assert (state == 'complete' and json.loads(content)['summary'] == summary) or (state == 'failed' and not summary)
                position = end
            assert position == len(raw) // 2
            assert db.execute("SELECT COUNT(*) FROM analysis_outputs WHERE status='failed'").fetchone() == (1,)
            attempts = db.execute('SELECT analysis_job_id,book_id,task,model,reported_total,state FROM ai_usage_attempts ORDER BY id').fetchall()
            assert len(attempts) == total and all(row == (job[0], 1, 'analysis', 'native-analysis', 27, 'complete') for row in attempts)
            assert report['tokens'] == total * 27
            assert not db.execute('SELECT 1 FROM read_ranges WHERE book_id=1 AND end>?', (position - 4,)).fetchall()
            settings = json.loads(db.execute('SELECT config FROM companion_settings WHERE book_id=1').fetchone()[0])
            assert settings['strict'] is True
        # Every unaffected raw table in the portable snapshot is identical after
        # restore. Only book paths and recovery of running tasks are transformed.
        snapshot_db, restored_db = databases[1:]
        tables = [row[0] for row in snapshot_db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
        for table in tables:
            if table in ('books', 'chapter_undo_meta', 'pdf_documents', 'file_cleanup'):
                continue
            escaped = table.replace('"', '""')
            columns = len(snapshot_db.execute(f'PRAGMA table_info("{escaped}")').fetchall())
            ordering = ','.join(str(i) for i in range(1, columns + 1))
            assert snapshot_db.execute(f'SELECT * FROM "{escaped}" ORDER BY {ordering}').fetchall() == restored_db.execute(f'SELECT * FROM "{escaped}" ORDER BY {ordering}').fetchall(), table
            compared += 1
    finally:
        for db in databases:
            db.close()
result = {'verified': True, 'schema': 17, 'realApiRequests': 0,
          'completeSegments': total, 'mockRequests': total, 'retainedFailedVersions': 1,
          'reportedTokens': total * 27, 'rawTablesCompared': compared,
          'sourceSha256': report['sourceHash'], 'unreadTailPreserved': True,
          'archiveAndRestoreVerified': True}
(root / 'audit.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
