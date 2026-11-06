"""Independently inspect only the owned native 0.29 directory-edit fixture."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('chapter-edit-v029-')
evidence = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
assert evidence['verified'] and evidence['schema'] == 18 and evidence['realApiCalls'] == 0
assert evidence['actualPointerSelectionTestedHere'] is False
assert evidence['readBefore'] == evidence['readAfterEditor']
assert evidence['readerDisplayedRange'] == [0, evidence['split']]
assert not (root / 'error.txt').exists()
original = root / 'originals/book.txt'
with original.open('rb') as stream:
    assert hashlib.file_digest(stream, 'sha256').hexdigest() == evidence['sourceSha256']
text = original.read_text(encoding='utf-8')
encoded = text.encode('utf-16-le')
assert len(encoded) // 2 == evidence['units']
with sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (18,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    book = evidence['book']
    assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,))) == text
    chapters = db.execute('SELECT ordinal,title,start,end FROM chapters WHERE book_id=? ORDER BY ordinal', (book,)).fetchall()
    assert chapters == [(0, '原目录', 0, evidence['split']), (1, '河边的新章节', evidence['split'], evidence['units'])]
    assert [list(c[2:]) for c in chapters] == evidence['chapterRanges']
    quote, = db.execute('SELECT start,end,body FROM quotes WHERE book_id=?', (book,)).fetchall()
    assert list(quote[:2]) == [evidence['split'], evidence['split'] + 2]
    assert quote[2] == encoded[quote[0]*2:quote[1]*2].decode('utf-16-le')
    assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone() == (0,)
    assert db.execute('SELECT COUNT(*) FROM chapter_undo_meta WHERE book_id=?', (book,)).fetchone() == (0,)
    revision = db.execute('SELECT revision FROM analysis_settings WHERE book_id=?', (book,)).fetchone()[0]
    assert revision > 1 and revision == evidence['analysisRevision']
for name in ('editor-after-undo', 'reader-return'):
    image = root / f'{name}.png'
    assert image.stat().st_size > 1000 and image.read_bytes()[:8] == b'\x89PNG\r\n\x1a\n'
result = {'verified': True, 'originalAndCanonicalTextPreserved': True,
          'splitAnchorPreserved': True, 'readScopeUnchangedDuringEditing': True,
          'quotePreserved': True, 'undoRestoredTwoChapters': True,
          'analysisRevision': revision, 'realApiCalls': 0, 'nativeScreenshots': 2,
          'limits': 'Canonical selection injected; physical selection separately tested.'}
output = root / 'audit.json'
assert not output.exists()
output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
