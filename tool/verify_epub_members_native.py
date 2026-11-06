"""Independent database, streamed archive, EPUB and screenshot checks."""
import argparse
import hashlib
import json
import sqlite3
import struct
import tempfile
import zipfile
from contextlib import closing
from pathlib import Path, PureWindowsPath

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.parent.name == 'integration'
assert root.name.startswith('epub-members-v049-')
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert r['verified'] and r['syntheticOnly'] and r['realApiRequests'] == 0 and r['schema'] == 27
assert r['mergedImageWidgets'] == 2 and r['undoImageWidgets'] == 1 and r['restoredUndoVerified']
assert r['actualReaderSurfaceAndDecodedImages']
assert r['canonical'] == '正文\n\n银狐沿河前行。\n\n'

def owned(stored):
    parts = PureWindowsPath(stored).parts
    suffix = parts[parts.index(root.name) + 1:]
    assert all(s not in ('.', '..') and ':' not in s for s in suffix)
    result = root.joinpath(*suffix).resolve()
    assert result.is_relative_to(root)
    return result

def digest(file):
    with file.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

def check(file, merged=False):
    with closing(sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (27,)
        assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 1
        text, cursor = '', 0
        for ordinal, start, body in db.execute('SELECT ordinal,start,body FROM blocks ORDER BY ordinal'):
            assert start == cursor
            text += body
            cursor += len(body.encode('utf-16-le')) // 2
        assert text == r['canonical'] and cursor == r['sourceUnits']
        assert db.execute('SELECT start,end,body FROM quotes').fetchone() == (0, 2, '正文')
        assert db.execute('SELECT start,end FROM read_ranges').fetchall() == [(0, 2)]
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()[0] == 0
        expected = [(0, 'OEBPS/Text/第0.xhtml'), (0 if merged else 1, 'OEBPS/Text/第1.xhtml'),
                    (1 if merged else 2, 'OEBPS/Text/第2.xhtml')]
        assert db.execute('SELECT chapter_ordinal,document FROM epub_chapter_documents ORDER BY chapter_ordinal,document').fetchall() == expected
        assert db.execute('SELECT count(*) FROM chapters').fetchone()[0] == (2 if merged else 3)
        undo = db.execute('SELECT chapter_ordinal,document FROM epub_chapter_documents_undo ORDER BY chapter_ordinal,document').fetchall()
        assert undo == ([(0, 'OEBPS/Text/第0.xhtml'), (1, 'OEBPS/Text/第1.xhtml'), (2, 'OEBPS/Text/第2.xhtml')] if merged else [])

source = owned(r['source'])
assert digest(source) == r['sourceSha256']
with zipfile.ZipFile(source) as epub:
    assert epub.testzip() is None
    for name in ['OEBPS/Images/a.png', 'OEBPS/Images/b.png']:
        assert epub.getinfo(name).file_size > 100
check(root / 'reader.sqlite')
check(owned(r['restored']) / 'reader.sqlite')

def header(stream):
    size, = struct.unpack('<I', stream.read(4))
    assert 2 <= size <= 8192
    return json.loads(stream.read(size))

with owned(r['backup']).open('rb') as stream, tempfile.TemporaryDirectory(dir=root, prefix='members-audit-') as temp:
    assert stream.read(8) == b'BANDU01\n'
    metadata = header(stream)
    assert metadata['schema'] == 27 and metadata['secrets'] is False
    seen = set()
    while True:
        entry = header(stream)
        if 'end' in entry:
            assert entry['end'] == len(seen) == 2 and stream.read() == b''
            break
        name = entry['name']
        assert name in {'reader.sqlite', f"originals/{r['bookId']}.epub"} and name not in seen
        file = Path(temp) / ('reader.sqlite' if name == 'reader.sqlite' else 'book.epub')
        remaining, h = entry['length'], hashlib.sha256()
        with file.open('xb') as output:
            while remaining:
                chunk = stream.read(min(65536, remaining))
                assert chunk
                output.write(chunk)
                h.update(chunk)
                remaining -= len(chunk)
        assert h.hexdigest() == entry['sha256']
        if name == 'reader.sqlite':
            check(file, merged=True)
        else:
            assert h.hexdigest() == r['sourceSha256']
        seen.add(name)
images = {}
for name in ['before.png', 'merged-editor.png', 'merged-images.png', 'merged-images-b.png', 'undo-images.png']:
    file = root / name
    with Image.open(file) as im:
        im.load()
        assert im.width >= 1000 and im.height >= 600
    images[name] = digest(file)
result = {'verified': True, 'sourceUnits': r['sourceUnits'], 'sourceSha256': r['sourceSha256'],
          'membershipUndoAndBackupVerified': True, 'canonicalQuotesAndReadRangesUnchanged': True,
          'realApiRequests': 0, 'images': images, 'visualReviewRequired': True,
          'partialProfileNotFullReleaseMemory': True}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
