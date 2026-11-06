"""Audit a native PDF workflow's stream backup and three SQLite snapshots."""
import argparse
import hashlib
import itertools
import json
from pathlib import Path, PureWindowsPath
import re
import sqlite3
import struct
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--root', required=True)
args = parser.parse_args()
root = Path(args.root).resolve()
assert root.name.startswith('pdf-v019-')
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert report['verified'] and report['synthetic'] and report['realRequests'] == 0 and report['mockRequests'] == 2
schema = report['schema']
assert schema in (14, 15)
fixture = Path(__file__).resolve().parent.parent / 'test' / 'fixtures' / 'pdf'
expected = json.loads((fixture / 'expected.json').read_text(encoding='utf-8'))
engine = json.loads((fixture.parents[2] / 'artifacts' / 'pdf-engine-v019-raw.json').read_text(encoding='utf-8'))

def native_path(value):
    parts = PureWindowsPath(value).parts
    assert parts.count(root.name) == 1
    relative = parts[parts.index(root.name) + 1:]
    assert relative and all(p not in ('.', '..') and ':' not in p for p in relative)
    result = root.joinpath(*relative).resolve()
    assert result.is_relative_to(root)
    return result

def header(stream):
    raw = stream.read(4)
    assert len(raw) == 4
    size, = struct.unpack('<I', raw)
    assert 2 <= size <= 8192
    raw = stream.read(size)
    assert len(raw) == size
    return json.loads(raw)

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()  # This fixture is only 60 KiB.

restored_root = native_path(report['restore'])
assert restored_root.is_relative_to(root / 'restored-libraries')
records = {}
with tempfile.TemporaryDirectory(prefix='audit-', dir=root) as temporary:
    snapshot_path = Path(temporary) / 'reader.sqlite'
    with native_path(report['backup']).open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'
        metadata = header(stream)
        assert metadata['schema'] == schema and metadata['secrets'] is False and metadata['books'] == 1
        while True:
            entry = header(stream)
            if 'end' in entry:
                assert entry['end'] == len(records) and not stream.read(1)
                break
            name = entry['name']
            assert name not in records and (name == 'reader.sqlite' or re.fullmatch(r'originals/[1-9][0-9]*\.pdf', name))
            remaining, sha = entry['length'], hashlib.sha256()
            assert type(remaining) is int and remaining >= 0
            target = snapshot_path.open('xb') if name == 'reader.sqlite' else None
            try:
                while remaining:
                    data = stream.read(min(262144, remaining))
                    assert data
                    remaining -= len(data)
                    sha.update(data)
                    if target:
                        target.write(data)
            finally:
                if target:
                    target.close()
            assert sha.hexdigest() == entry['sha256']
            records[name] = entry
    databases = [sqlite3.connect(path.as_uri() + '?mode=ro', uri=True) for path in [snapshot_path, root / 'reader.sqlite', restored_root / 'reader.sqlite']]
    try:
        for db in databases:
            assert db.execute('pragma integrity_check').fetchone() == ('ok',)
            assert not list(db.execute('pragma foreign_key_check'))
            assert db.execute('pragma user_version').fetchone() == (schema,)
            assert db.execute('select count(*) from pdf_pages').fetchone() == (8,)
            assert db.execute('select count(*) from ai_explanations').fetchone() == (2,)
            raw = b''
            cursor = 0
            for start, body in db.execute('select start,body from blocks order by ordinal'):
                assert start == cursor
                encoded = body.encode('utf-16-le')
                raw += encoded
                cursor += len(encoded) // 2
            canonical = ''.join(p['structuredText'] + '\n' if p['structuredText'].strip() else '' for p in engine['pages'])
            assert raw == canonical.encode('utf-16-le') and cursor == report['units']
            for ordinal, start, end, sha in db.execute('select ordinal,start,end,hash from pdf_pages order by ordinal'):
                text = raw[start * 2:end * 2].decode('utf-16-le')
                assert text == engine['pages'][ordinal]['structuredText']
                assert hashlib.sha256(text.encode('utf-8')).hexdigest() == sha
            assert db.execute('select start=end from pdf_pages where ordinal=4').fetchone() == (1,)
            for a, z in db.execute('select start,end from read_ranges'):
                second = db.execute('select start,end from pdf_pages where ordinal=1').fetchone()
                assert not (a < second[1] and z > second[0])
        tables = sorted(r[0] for r in databases[0].execute("select name from sqlite_master where type='table' and name not like 'sqlite_%'"))
        compared = [t for t in tables if t not in ('books', 'pdf_documents', 'file_cleanup')]
        sentinel = object()
        for table in compared:
            assert re.fullmatch(r'[a-z_]+', table)
            columns = len(list(databases[0].execute(f'pragma table_info({table})')))
            query = f'select * from {table} order by ' + ','.join(str(i + 1) for i in range(columns))
            for rows in itertools.zip_longest(*(db.execute(query) for db in databases), fillvalue=sentinel):
                assert rows[0] == rows[1] == rows[2], table
        for n, db in enumerate(databases):
            id, path = db.execute('select id,path from books').fetchone()
            binding, = db.execute('select source_path from pdf_documents').fetchone()
            assert binding == path
            if n == 0:
                assert path == f'originals/{id}.pdf'
            else:
                actual = native_path(path)
                assert actual.is_relative_to((root if n == 1 else restored_root) / 'originals')
                assert digest(actual) == expected['sha256'] == records[f'originals/{id}.pdf']['sha256']
        result = {'verified': True, 'schema': schema, 'rawTablesCompared': len(compared), 'pages': 8, 'canonicalUnits': report['units'], 'supplementaryUnicodeVerified': True, 'unreadSecondPagePreserved': True, 'sourceSha256': expected['sha256'], 'newPrivatePathsVerified': True, 'credentialsIncluded': False}
    finally:
        for db in databases:
            db.close()
(root / 'independent-audit.json').write_text(json.dumps(result, indent=2), encoding='utf-8')
print(json.dumps(result))
