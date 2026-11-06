"""Independent quota pause/reset/version retention and full backup audit."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import struct
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('ai-quota-v024-')
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert report['verified'] and report['realRequests'] == 0 and report['mockRequests'] == 4
assert report['blockedRequests'] == 1 and report['quotaAfterAttemptId'] == 2 and report['roundTokens'] == 13
assert report['schema'] == 16 and report['filteredTokensBeforeQuota'] == 13
original = root / 'originals/scene.txt'
source_hash = hashlib.sha256(original.read_bytes()).hexdigest()
assert source_hash == report['sourceSha256']

def header(stream):
    raw = stream.read(4)
    assert len(raw) == 4
    length = struct.unpack('<I', raw)[0]
    assert 2 <= length <= 8192
    raw = stream.read(length)
    assert len(raw) == length
    return json.loads(raw)

with tempfile.TemporaryDirectory(prefix='audit-', dir=root) as temporary:
    snapshot = Path(temporary) / 'reader.sqlite'
    records = {}
    archives = list((root / 'backup-work').glob('*.bandu'))
    assert len(archives) == 1
    with archives[0].open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'
        meta = header(stream)
        assert meta['schema'] == 16 and meta['secrets'] is False and meta['books'] == 1
        while True:
            entry = header(stream)
            if 'end' in entry:
                assert entry['end'] == len(records) == 2 and not stream.read(1)
                break
            name, remaining = entry['name'], entry['length']
            assert name not in records and (name == 'reader.sqlite' or re.fullmatch(r'originals/[1-9][0-9]*\.txt', name))
            assert type(remaining) is int and 0 <= remaining <= 100 * 1024 * 1024
            digest = hashlib.sha256()
            target = snapshot.open('xb') if name == 'reader.sqlite' else None
            try:
                while remaining:
                    data = stream.read(min(262144, remaining))
                    assert data
                    remaining -= len(data)
                    digest.update(data)
                    if target:
                        target.write(data)
            finally:
                if target:
                    target.close()
            assert digest.hexdigest() == entry['sha256']
            if name != 'reader.sqlite':
                assert digest.hexdigest() == source_hash
            records[name] = entry
    restored = list((root / 'restored-libraries').glob('restore-*/reader.sqlite'))
    assert len(restored) == 1
    databases = [sqlite3.connect(p.as_uri() + '?mode=ro', uri=True)
                 for p in (root / 'reader.sqlite', snapshot, restored[0])]
    try:
        for db in databases:
            assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
            assert not db.execute('PRAGMA foreign_key_check').fetchall()
            assert db.execute('PRAGMA user_version').fetchone() == (16,)
            rows = db.execute('SELECT book_id,task,model,reported_total,state,output_limit FROM ai_usage_attempts ORDER BY id').fetchall()
            assert [r[1] for r in rows] == ['explanation', 'followUp', 'apiProbe', 'followUp']
            assert [r[2] for r in rows] == report['models'] == ['ui-explain', 'ui-follow', 'native-base', 'ui-follow']
            assert all(r[3] == 13 and r[4] == 'complete' for r in rows)
            assert rows[0][0] == rows[1][0] == 1 and rows[2][0] is None and rows[2][5] == 64 and rows[3][0] == 1
            assert db.execute('SELECT sum(reported_total) FROM ai_usage_attempts').fetchone() == (52,)
            assert db.execute('SELECT sum(reported_total) FROM ai_usage_attempts WHERE book_id=1').fetchone() == (39,)
            assert db.execute('SELECT count(*) FROM ai_usage_attempts WHERE reported_total IS NULL').fetchone() == (0,)
            config = json.loads(db.execute('SELECT config FROM companion_settings WHERE book_id=1').fetchone()[0])
            assert config['strict'] is True and config['taskRoutes']['explanation']['model'] == 'ui-explain'
            assert config['taskRoutes']['followUp']['model'] == 'ui-follow'
            assert config['quota'] == {'mode':'pause','limit':20,'afterAttemptId':2}
            assert db.execute('SELECT sum(reported_total) FROM ai_usage_attempts WHERE book_id=1 AND id>2').fetchone() == (13,)
            assert db.execute("SELECT sum(reported_total) FROM ai_usage_attempts WHERE task='followUp' AND id<=3").fetchone() == (13,)
            history = db.execute('SELECT status,error,usage FROM ai_explanations ORDER BY id').fetchall()
            assert len(history) == 4 and [h[0] for h in history] == ['complete','complete','failed','complete']
            assert '额度' in history[2][1] and history[2][2] is None
            assert [h[2] for h in history if h[0]=='complete'] == [13,13,13]
            profile = json.loads(db.execute('SELECT config FROM api_profiles').fetchone()[0])
            assert profile['model'] == 'native-base' and profile['requestUsage'] is True
            canonical = ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=1 ORDER BY ordinal'))
            with original.open(encoding='utf-8', newline='') as stream:
                assert stream.read() == canonical
            raw = canonical.encode('utf-16-le')
            a, z = report['selected']
            for row in db.execute('SELECT start,end,source,profile,usage FROM ai_explanations ORDER BY id'):
                assert (row[0], row[1]) == (a, z)
                assert row[2] == raw[a*2:z*2].decode('utf-16-le') and row[4] in (None,13)
            future = canonical.index('这里仍是')
            assert not db.execute('SELECT 1 FROM read_ranges WHERE book_id=1 AND start<? AND end>?', (len(canonical), future)).fetchall()
            ledger = '|'.join(str(value) for row in db.execute('SELECT * FROM ai_usage_attempts') for value in row)
            assert 'native-test-only' not in ledger and '银狐走过石桥' not in ledger
        tables = [r[0] for r in databases[0].execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")]
        # Schema15 had 39 tables including FTS shadow tables. Earlier PDF
        # audits compared36 directly and checked3 path/cleanup tables apart.
        # Compare all40 snapshot/restore tables exactly. The still-open live
        # reader can advance reading_visits.updated when teardown ends a visit;
        # validate that monotonic timestamp separately, not as snapshot loss.
        assert len(tables) == 40 and 'ai_usage_attempts' in tables
        for table in tables:
            assert re.fullmatch('[a-z_]+', table)
            compared = []
            for db in databases:
                columns = [r[1] for r in db.execute(f'PRAGMA table_info({table})')]
                rows = []
                for row in db.execute(f'SELECT * FROM {table}'):
                    values = list(row)
                    if table == 'books':
                        values[columns.index('path')] = f'originals/{values[columns.index("id")]}.txt'
                    rows.append(tuple(values))
                compared.append(sorted(rows, key=repr))
            assert compared[1] == compared[2], table
            if table == 'reading_visits':
                updated = columns.index('updated')
                assert len(compared[0]) == len(compared[1])
                for live, saved in zip(compared[0], compared[1]):
                    assert live[:updated] + live[updated+1:] == saved[:updated] + saved[updated+1:]
                    assert live[updated] >= saved[updated]
            else:
                assert compared[0] == compared[1], table
    finally:
        for db in databases:
            db.close()
result = {'verified': True, 'schema': 16, 'rawTablesCompared': 40,
          'models': report['models'], 'reportedTokens': 52, 'bookTokens': 39, 'quotaAfterId': 2, 'roundTokens': 13, 'blockedRequests': 1,
          'separateGlobalProbe': True, 'sourceSha256': source_hash,
          'unreadGapPreserved': True, 'credentialsIncluded': False, 'realRequests': 0}
(root / 'independent-audit.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
