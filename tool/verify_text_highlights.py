"""Independently verify native text highlights against SQLite, files and pixels."""
import argparse
import hashlib
import json
import sqlite3
from pathlib import Path

from PIL import Image

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--fixtures', type=Path, required=True)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('text-highlights-v022-')
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
expected = json.loads((args.fixtures / 'manifest.json').read_text(encoding='utf-8'))
assert report['verified'] and report['realRequests'] == 0 and expected['synthetic']
assert len(report['cases']) == 3

def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        while data := stream.read(1024 * 1024):
            h.update(data)
    return h.hexdigest()

def amber(path):
    with Image.open(path) as image:
        return sum(1 for r, g, b in image.convert('RGB').getdata()
                   if r >= 250 and 220 <= g <= 235 and 150 <= b <= 175)

db = sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)
db.row_factory = sqlite3.Row
audits = []
try:
    assert db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    assert db.execute('PRAGMA user_version').fetchone()[0] == 15
    for case in report['cases']:
        book, name = case['book'], case['name']
        original = root / 'originals' / name
        known = next(item for item in expected['files'] if item['name'] == name)
        assert digest(original) == case['sourceSha256'] == known['sha256']
        canonical = hashlib.sha256()
        units = 0
        for ordinal, row in enumerate(db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,))):
            assert row['ordinal'] == ordinal and row['start'] == units
            data = row['body'].encode('utf-16-le')
            canonical.update(data)
            units += len(data) // 2
        assert units == case['units']
        if name != 'novel.epub':
            source = hashlib.sha256()
            with original.open(encoding='utf-8', newline='') as stream:
                while text := stream.read(65536):
                    source.update(text.encode('utf-16-le'))
            assert source.digest() == canonical.digest()
        if name == 'novel.txt':
            assert units == expected['txtUtf16Units'] == 20000000
        if name == 'novel.epub':
            assert db.execute('SELECT count(*) FROM epub_runs WHERE book_id=?', (book,)).fetchone()[0] > 0
        quotes = db.execute('SELECT start,end,body FROM quotes WHERE book_id=?', (book,)).fetchall()
        assert len(quotes) == 40
        assert db.execute('SELECT count(*) FROM reading_marks WHERE book_id=?', (book,)).fetchone()[0] == 40
        assert all(row['start'] == units - 10 and row['end'] == units - 8 for row in quotes)
        assert not db.execute('SELECT 1 FROM read_ranges WHERE book_id=? AND start<? AND end>?', (book, units - 8, units - 10)).fetchall()
        for a, z in [case['selection'], (quotes[0]['start'], quotes[0]['end'])]:
            blocks = db.execute('SELECT start,body FROM blocks WHERE book_id=? AND start<? ORDER BY start DESC LIMIT 2', (book, z)).fetchall()[::-1]
            raw = ''.join(block['body'] for block in blocks).encode('utf-16-le')
            body = raw[(a - blocks[0]['start']) * 2:(z - blocks[0]['start']) * 2].decode('utf-16-le')
            assert body == (case['copied'] if a == case['selection'][0] else quotes[0]['body'])
        prefix = name.replace('.', '-')
        painted = amber(root / (prefix + '-painted.png'))
        deleted = amber(root / (prefix + '-deleted.png'))
        assert painted > 50 and deleted == 0, (name, painted, deleted)
        audits.append({'name': name, 'units': units, 'canonicalSha256': canonical.hexdigest(),
                       'paintedAmberPixels': painted, 'deletedAmberPixels': deleted,
                       'remainingHighlights': len(quotes)})
finally:
    db.close()
result = {'verified': True, 'cases': audits, 'schema': 15, 'realRequests': 0,
          'allTextBlocksChecked': True, 'originalSourceFilesUnchanged': True}
(root / 'independent-audit.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
