"""Stream and independently verify a synthetic v0.18 comic backup with Python ZIP/SQLite."""
import argparse
import hashlib
import itertools
import json
import re
import sqlite3
import struct
import tempfile
import zipfile
from pathlib import Path, PureWindowsPath

parser = argparse.ArgumentParser()
parser.add_argument('--root', required=True)
parser.add_argument('--manifest', required=True)
args = parser.parse_args()
root = Path(args.root).resolve()
assert root.name.startswith('comics-v018-')
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert report['verified'] and report['synthetic'] and report['requests'] == 0 and report['schema'] in (13, 14)
schema = report['schema']
manifest = json.loads(Path(args.manifest).read_text(encoding='utf-8'))
expected = next(b for b in manifest['books'] if b['pages'] == report['pages'])
def native_path(value):
    # The native test uses a temporary ASCII drive alias, unmapped on exit.
    parts = PureWindowsPath(value).parts
    assert parts.count(root.name) == 1
    relative = parts[parts.index(root.name) + 1:]
    assert relative and all(p not in ('.', '..') and ':' not in p for p in relative)
    return root.joinpath(*relative).resolve()

restored_root = native_path(report['restore'])
assert restored_root.is_relative_to(root / 'restored-libraries')

def header(stream):
    length = stream.read(4); assert len(length) == 4
    size, = struct.unpack('<I', length); assert 2 <= size <= 8192
    data = stream.read(size); assert len(data) == size
    return json.loads(data)

def digest_file(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        while data := stream.read(262144): h.update(data)
    return h.hexdigest()

records = {}
with tempfile.TemporaryDirectory(prefix='audit-', dir=root) as temporary:
    db_path = Path(temporary) / 'reader.sqlite'
    with native_path(report['backup']).open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'
        metadata = header(stream)
        assert metadata['schema'] == schema and metadata['secrets'] is False and metadata['books'] == 1
        while True:
            entry = header(stream)
            if 'end' in entry:
                assert entry['end'] == len(records) and not stream.read(1)
                break
            name = entry['name']; assert name not in records
            assert name == 'reader.sqlite' or re.fullmatch(r'originals/[1-9][0-9]*\.cbz', name)
            remaining = entry['length']; assert type(remaining) is int and remaining >= 0
            digest = hashlib.sha256()
            target = db_path.open('xb') if name == 'reader.sqlite' else None
            try:
                while remaining:
                    data = stream.read(min(262144, remaining)); assert data
                    remaining -= len(data); digest.update(data)
                    if target: target.write(data)
            finally:
                if target: target.close()
            assert digest.hexdigest() == entry['sha256']; records[name] = entry
    databases = [sqlite3.connect(path.as_uri() + '?mode=ro', uri=True) for path in
                 [db_path, root / 'reader.sqlite', restored_root / 'reader.sqlite']]
    try:
        snapshot, original, restored = databases
        for db in databases:
            assert db.execute('pragma integrity_check').fetchone() == ('ok',)
            assert not list(db.execute('pragma foreign_key_check'))
            assert db.execute('pragma user_version').fetchone() == (schema,)
            assert db.execute('select count(*) from api_profiles').fetchone() == (0,)
            assert db.execute('select count(*) from comic_pages').fetchone() == (report['pages'],)
            assert db.execute('select count(*) from blocks').fetchone() == (0,)
        tables = sorted(r[0] for r in snapshot.execute("select name from sqlite_master where type='table' and name not like 'sqlite_%'"))
        compared = [t for t in tables if t not in ('books', 'file_cleanup')]
        sentinel = object()
        for table in compared:
            assert re.fullmatch(r'[a-z_]+', table)
            columns = len(list(snapshot.execute(f'pragma table_info({table})')))
            sql = f'select * from {table} order by ' + ','.join(str(i + 1) for i in range(columns))
            for a, b, c in itertools.zip_longest(*(db.execute(sql) for db in databases), fillvalue=sentinel): assert a == b == c, table
        id, portable = snapshot.execute('select id,path from books').fetchone()
        old_path = native_path(original.execute('select path from books').fetchone()[0])
        new_path = native_path(restored.execute('select path from books').fetchone()[0])
        assert old_path.resolve().is_relative_to(root / 'originals')
        assert new_path.resolve().is_relative_to(restored_root / 'originals')
        assert portable == f'originals/{id}.cbz'
        assert digest_file(old_path) == digest_file(new_path) == records[portable]['sha256'] == expected['sha256']
        with zipfile.ZipFile(new_path) as archive:
            for index, sample in expected['samples'].items():
                ordinal = int(index)
                row = restored.execute('select name,header_offset,data_offset,bytes,crc32,method from comic_pages where ordinal=?', (ordinal,)).fetchone()
                name, header_offset, data_offset, size, crc, method = row
                info = archive.getinfo(name)
                assert name == sample['name'] and header_offset == info.header_offset and size == info.file_size == sample['bytes']
                assert crc == info.CRC and method == info.compress_type and data_offset > header_offset
                assert hashlib.sha256(archive.read(name)).hexdigest() == sample['sha256']
        result = {'verified': True, 'schema': schema, 'archiveEntries': len(records), 'pages': report['pages'],
                  'rawTablesCompared': len(compared), 'samplePagesChecked': list(expected['samples']),
                  'fullOriginalSha256': expected['sha256'], 'newPrivatePathsVerified': True, 'credentialsIncluded': False}
    finally:
        for db in databases: db.close()
(root / 'independent-audit.json').write_text(json.dumps(result, indent=2), encoding='utf-8')
print(json.dumps(result))
