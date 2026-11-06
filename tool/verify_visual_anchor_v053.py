"""Inspect only owned synthetic native visual-position evidence."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path, PureWindowsPath
import sqlite3
import zipfile

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('visual-anchor-v053-')
assert not a.output.exists()
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert r['verified'] and r['synthetic'] and r['normalAppEntryUsed'] and r['partialProfileNotReleaseMemory']
assert r['realRequests'] == r['textUnits'] == 0 and r['schema'] == 28
def owned(value):
    parts = PureWindowsPath(value).parts
    suffix = parts[parts.index(root.name) + 1:]
    assert all(s not in ('.', '..') and ':' not in s for s in suffix)
    path = root.joinpath(*suffix).resolve()
    assert path.is_relative_to(root)
    return path
def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()
source = owned(r['path'])
assert digest(source) == r['sourceSha256'] == digest(root / 'fixture.epub')
visual = r['savedVisual']
assert visual['offset'] == 0 and visual['occurrence'] == 0
assert visual['document'] == 'OEBPS/Text/第1.xhtml' and visual['resource'] == 'OEBPS/Images/page1.png'
assert 0 <= visual['fraction'] <= 1
with zipfile.ZipFile(source) as archive:
    assert archive.testzip() is None
    assert len([n for n in archive.namelist() if n.endswith('.png')]) == 3
def database(path):
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (28,)
        assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT count(*),sum(units),sum(blocks) FROM books').fetchone() == (1, 0, 0)
        assert db.execute('SELECT count(*) FROM chapters').fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM epub_chapter_documents').fetchone() == (3,)
        assert db.execute('SELECT count(*) FROM epub_runs WHERE image IS NOT NULL').fetchone() == (3,)
        options = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=?', (r['bookId'],)).fetchone()[0])
        assert options['epubVisualPosition'] == visual
        assert db.execute('SELECT source_offset,font_size,chapter_ordinal FROM reading_state').fetchone() == (0, 24.0, 0)
        assert db.execute('SELECT count(*) FROM read_ranges').fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone() == (0,)
database(root / 'reader.sqlite')
database(owned(r['restored']) / 'reader.sqlite')
images = {}
for name in ['restored-second-image.png', 'scrolled-within-image.png', 'reopened-same-image.png']:
    with Image.open(root / name) as image:
        image.verify()
    images[name] = digest(root / name)
result = dict(verified=True, synthetic=True, realRequests=0, immutableOriginalVerified=True,
    mergedDocumentsVerified=True, savedVisualPositionVerified=True, restoredBackupPositionVerified=True,
    images=images, root=str(root))
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
