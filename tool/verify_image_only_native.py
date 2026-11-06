"""Independent verification that image-only reading never fabricates source text."""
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
assert root.name.startswith('image-only-v050-')
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert r['verified'] and r['syntheticOnly'] and r['schema'] == 27
assert r['realApiRequests'] == r['generationAttempts'] == r['vaultReads'] == 0
assert r['sourceUnits'] == r['canonicalBlocks'] == r['readUnits'] == r['savedOffset'] == 0
assert r['savedChapterOrdinal'] == 1 and r['savedFontSize'] == 24
assert r['textAiButtonDisabled'] and r['decodedImageAndFullAppReaderVerified']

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

def check(file, portable=False):
    with closing(sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (27,)
        assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT units,blocks,state FROM books').fetchall() == [(0, 0, 'ready')]
        if portable:
            assert db.execute('SELECT path FROM books').fetchone()[0] == f"originals/{r['bookId']}.epub"
        for table in ['blocks', 'quotes', 'read_ranges', 'ai_usage_attempts', 'ai_explanations', 'epub_chapter_documents_undo']:
            assert db.execute(f'SELECT count(*) FROM {table}').fetchone()[0] == 0
        assert db.execute('SELECT source_offset,font_size,chapter_ordinal FROM reading_state').fetchone() == (0, 24, 1)
        assert db.execute('SELECT ordinal,start,end FROM chapters ORDER BY ordinal').fetchall() == [(0, 0, 0), (1, 0, 0)]
        assert db.execute('SELECT chapter_ordinal,document FROM epub_chapter_documents ORDER BY chapter_ordinal').fetchall() == [
            (0, 'OEBPS/Text/第0.xhtml'), (1, 'OEBPS/Text/第1.xhtml')]
        assert {row[0] for row in db.execute('SELECT DISTINCT position FROM reading_visits')} == {0}
        assert {row[0] for row in db.execute('SELECT DISTINCT chapter_ordinal FROM reading_visits')} == {0, 1}
        assert db.execute('SELECT count(*) FROM epub_runs WHERE image IS NOT NULL AND start=0 AND end=0').fetchone()[0] == 2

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

with owned(r['backup']).open('rb') as stream, tempfile.TemporaryDirectory(dir=root, prefix='images-audit-') as temp:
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
            check(file, portable=True)
        else:
            assert h.hexdigest() == r['sourceSha256']
        seen.add(name)
images = {}
for name in ['first-chapter.png', 'second-chapter.png', 'restored-chapter.png']:
    file = root / name
    with Image.open(file) as im:
        im.load()
        assert im.width >= 1000 and im.height >= 600
    images[name] = digest(file)
result = {'verified': True, 'sourceUnits': 0, 'canonicalBlocks': 0, 'readUnits': 0,
          'chapterRestoreAndPortableBackupVerified': True, 'realApiRequests': 0, 'vaultReads': 0,
          'images': images, 'visualReviewRequired': True, 'profileNotReleaseMemory': True}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
