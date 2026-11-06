"""Audit only owned synthetic folder/storage native evidence, without app code."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path, PureWindowsPath
import sqlite3
import struct
import tempfile
import zipfile

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('folder-storage-v052-')
assert not a.output.exists()
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert r['verified'] and r['synthetic'] and r['normalAppEntryUsed']
assert r['schema'] == 28 and r['realRequests'] == 0
assert r['logicalBooks'] == 1 and r['sourceVersions'] == 2
old, new = r['oldBookId'], r['newBookId']
assert old != new

def owned(value):
    parts = PureWindowsPath(value).parts
    suffix = parts[parts.index(root.name) + 1:]
    assert all(s not in ('.', '..') and ':' not in s for s in suffix)
    path = root.joinpath(*suffix).resolve()
    assert path.is_relative_to(root)
    return path

def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()

raw = {old: owned(r['oldPath']), new: owned(r['newPath'])}
hashes = {old: r['oldSha256'], new: r['newSha256']}
for book, expected_names in [(old, ['1.png']), (new, ['1.png', '2.png'])]:
    assert digest(raw[book]) == hashes[book]
    with zipfile.ZipFile(raw[book]) as archive:
        assert archive.namelist() == expected_names and archive.testzip() is None
        for name in expected_names:
            assert archive.read(name) == (root / '漫画.v1' / name).read_bytes()
assert not owned(r['oldCache']).exists() and owned(r['newCache']).is_file()

def database(path):
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (28,)
        assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT id,kind,units,state FROM books ORDER BY id').fetchall() == [
            (old, 'comic', 1, 'ready'), (new, 'comic', 2, 'ready')]
        assert db.execute('SELECT current_book_id FROM book_families').fetchall() == [(new,)]
        assert db.execute('SELECT book_id,revision,parent_book_id FROM book_versions ORDER BY revision').fetchall() == [(old, 1, None), (new, 2, old)]
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM blocks').fetchone() == (0,)
        assert db.execute('SELECT book_id,count(*) FROM comic_pages GROUP BY book_id ORDER BY book_id').fetchall() == [(old, 1), (new, 2)]
        for book, path in raw.items():
            assert db.execute('SELECT format,bytes,sha256 FROM original_fingerprints WHERE book_id=?', (book,)).fetchone() == ('comic', path.stat().st_size, hashes[book])

database(root / 'reader.sqlite')
database(owned(r['restored']) / 'reader.sqlite')
with owned(r['backup']).open('rb') as stream, tempfile.TemporaryDirectory(prefix='bandu-audit-v052-', dir=root) as temp:
    assert stream.read(8) == b'BANDU01\n'
    def header():
        size = struct.unpack('<I', stream.read(4))[0]
        assert 0 < size <= 8192
        return json.loads(stream.read(size))
    meta = header()
    assert meta['books'] == 2 and meta['logicalBooks'] == 1
    seen = set()
    while True:
        item = header()
        if 'end' in item:
            assert item['end'] == len(seen) == 3 and not stream.read(1)
            break
        name = item['name']
        assert name not in seen and name in {'reader.sqlite', f'originals/{old}.cbz', f'originals/{new}.cbz'}
        path = Path(temp) / Path(name).name
        h, remaining = hashlib.sha256(), item['length']
        with path.open('xb') as output:
            while remaining:
                chunk = stream.read(min(65536, remaining))
                assert chunk
                output.write(chunk)
                h.update(chunk)
                remaining -= len(chunk)
        assert h.hexdigest() == item['sha256']
        if name == 'reader.sqlite':
            database(path)
        else:
            assert h.hexdigest() == hashes[int(path.stem)]
        seen.add(name)
images = {}
for name in ['folder-update-choice.png', 'new-comic-reader.png', 'logical-storage.png', 'old-cache-preview.png']:
    with Image.open(root / name) as im:
        im.verify()
    images[name] = digest(root / name)
result = {'verified': True, 'synthetic': True, 'realRequests': 0, 'sourceImagesUnchanged': True,
          'oldAndNewArchivesVerified': True, 'versionSpecificCacheCleanupVerified': True,
          'logicalRestoreCountsVerified': True, 'databaseAndArchiveVerified': True,
          'root': str(root), 'images': images}
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
