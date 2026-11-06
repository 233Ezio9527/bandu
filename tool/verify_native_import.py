"""Independently inspect the synthetic import backup, without the app's decoder."""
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
parser.add_argument('--expected', required=True)
args = parser.parse_args()
root = Path(args.root).resolve()
assert root.name.startswith('import-v017-')
native = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert native['verified'] and native['realRequests'] == 0 and native['units'] == 20_000_000
assert native['picker'].startswith('fixture stub')
archive = next((root / 'backup-work').glob('*.bandu'))


def header(stream):
    size_bytes = stream.read(4)
    assert len(size_bytes) == 4
    size = struct.unpack('<I', size_bytes)[0]
    assert 2 <= size <= 8192
    data = stream.read(size)
    assert len(data) == size
    return json.loads(data)


def digest_file(file):
    digest = hashlib.sha256()
    with file.open('rb') as stream:
        while chunk := stream.read(256 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def identifier(name):
    return '"' + name.replace('"', '""') + '"'


records = {}
with tempfile.TemporaryDirectory(prefix='audit-', dir=root) as temporary:
    assert Path(temporary).resolve().is_relative_to(root)
    db_path = Path(temporary) / 'reader.sqlite'
    with archive.open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'
        metadata = header(stream)
        assert metadata['secrets'] is False and metadata['schema'] == 12
        while True:
            record = header(stream)
            if 'end' in record:
                assert record['end'] == len(records) and not stream.read(1)
                break
            name = record['name']
            assert name not in records
            assert name == 'reader.sqlite' or re.fullmatch(r'originals/[1-9][0-9]*\.(txt|md|epub|pdf)', name)
            remaining = record['length']
            assert isinstance(remaining, int) and remaining >= 0
            digest = hashlib.sha256()
            target = db_path.open('xb') if name == 'reader.sqlite' else None
            try:
                while remaining:
                    chunk = stream.read(min(256 * 1024, remaining))
                    assert chunk
                    remaining -= len(chunk)
                    digest.update(chunk)
                    if target:
                        target.write(chunk)
            finally:
                if target:
                    target.close()
            assert digest.hexdigest() == record['sha256']
            records[name] = record
    snapshot = sqlite3.connect(db_path)
    original = sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)
    marker = max((root / 'library-activations').glob('*.json'))
    restored_root = root / 'restored-libraries' / json.loads(marker.read_text(encoding='utf-8'))['library']
    assert restored_root.resolve().is_relative_to(root)
    restored = sqlite3.connect((restored_root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)
    try:
        for db in (snapshot, original, restored):
            assert db.execute('pragma integrity_check').fetchone() == ('ok',)
            assert not list(db.execute('pragma foreign_key_check'))
            assert db.execute('pragma user_version').fetchone()[0] == 12
            assert db.execute('select count(*) from api_profiles').fetchone()[0] == 0
        tables = sorted(row[0] for row in snapshot.execute("select name from sqlite_master where type='table' and name not like 'sqlite_%'"))
        assert tables == sorted(row[0] for row in original.execute("select name from sqlite_master where type='table' and name not like 'sqlite_%'"))
        compared = [t for t in tables if t not in ('books', 'file_cleanup')]
        sentinel = object()
        for table in compared:
            count = len(list(snapshot.execute(f'pragma table_info({identifier(table)})')))
            order = ','.join(str(i + 1) for i in range(count))
            sql = f'select * from {identifier(table)} order by {order}'
            for left, right, third in itertools.zip_longest(snapshot.execute(sql), original.execute(sql), restored.execute(sql), fillvalue=sentinel):
                assert left == right == third, table
        fields = 'id,title,units,blocks,state,kind'
        books = list(snapshot.execute(f'select {fields} from books order by id'))
        assert books == list(original.execute(f'select {fields} from books order by id'))
        assert books == list(restored.execute(f'select {fields} from books order by id'))
        assert len(books) == metadata['books'] == 3
        assert sum(book[4] == 'ready' for book in books) == 2
        assert sum(book[4] == 'failed' for book in books) == 1
        assert not list(snapshot.execute('select * from file_cleanup'))
        for book_id, path in snapshot.execute('select id,path from books'):
            assert path == f'originals/{book_id}.txt'
            old_path = original.execute('select path from books where id=?', (book_id,)).fetchone()[0]
            old_file = root / 'originals' / PureWindowsPath(old_path).name
            assert digest_file(old_file) == records[path]['sha256']
            assert digest_file(restored_root / path) == records[path]['sha256']
            new_path = restored.execute('select path from books where id=?', (book_id,)).fetchone()[0]
            assert PureWindowsPath(new_path).as_posix().endswith('/' + restored_root.name + '/' + path)
        big = next(book for book in books if book[2] == 20_000_000)
        expected = next(item for item in json.loads(Path(args.expected).read_text(encoding='utf-8')) if item['encoding'] == 'utf16le')
        digest = hashlib.sha256()
        position, count = 0, 0
        for ordinal, start, body in snapshot.execute('select ordinal,start,body from blocks where book_id=? order by ordinal', (big[0],)):
            encoded = body.encode('utf-16-le')
            assert ordinal == count and start == position
            position += len(encoded) // 2
            count += 1
            digest.update(encoded)
        assert position == big[2] == expected['units'] and count == big[3]
        assert digest.hexdigest() == expected['canonicalUtf16leSha256']
        result = {'verified': True, 'archiveBytes': archive.stat().st_size,
                  'entries': len(records), 'books': len(books), 'rawTablesCompared': len(compared),
                  'portableAndRestoredPathsVerified': True, 'allOriginalHashesVerified': True,
                  'canonicalUnits': position, 'canonicalBlocks': count,
                  'canonicalUtf16leSha256': digest.hexdigest(), 'credentialsIncluded': False}
    finally:
        snapshot.close()
        original.close()
        restored.close()
(root / 'independent-audit.json').write_text(json.dumps(result, indent=2), encoding='utf-8')
print(json.dumps(result))
