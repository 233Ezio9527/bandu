"""Independently audit native PDF annotations, fitted geometry and source data."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

from PIL import Image

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert report['verified'] and report['realRequests'] == 0
assert report['keyboardSourcePagesVerified'] and report['modifierDidNotTurnPage']
assert report['olderHighlightRendered'] and report['deletedHighlightRemoved']
assert report['initialHighlights'] == 51 and report['sourcePages'] == 8
layouts = report['layouts']
assert len(layouts) == 6
assert sum(p['fit'] == 'page' for p in layouts) == 4
for layout in layouts:
    assert layout['pageWidth'] <= layout['viewportWidth'] + 1
    if layout['fit'] == 'page':
        assert layout['pageHeight'] <= layout['viewportHeight'] + 1
    else:
        assert abs(layout['pageWidth'] - layout['viewportWidth'] + 16) <= 1
for name in ('page', 'fraction', 'xFraction', 'zoomRatio'):
    assert abs(report['customBefore'][name] - report['customAfter'][name]) <= .001

db = sqlite3.connect(f'{(root / "reader.sqlite").as_uri()}?mode=ro', uri=True)
db.row_factory = sqlite3.Row
try:
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    book = db.execute("SELECT * FROM books WHERE kind='pdf'").fetchone()
    source = root / 'originals' / Path(book['path'].replace('\\', '/')).name
    fixture = Path(__file__).resolve().parent.parent / 'test/fixtures/pdf/mixed.pdf'
    digest = hashlib.sha256(source.read_bytes()).hexdigest()
    assert digest == hashlib.sha256(fixture.read_bytes()).hexdigest()
    pages = db.execute('SELECT * FROM pdf_pages ORDER BY ordinal').fetchall()
    assert len(pages) == 8
    assert db.execute('SELECT count(*) FROM quotes').fetchone()[0] == 50
    assert db.execute('SELECT count(*) FROM reading_marks').fetchone()[0] == 50
    for quote in db.execute('SELECT start,end FROM quotes'):
        assert (quote['start'], quote['end']) == (pages[7]['start'], pages[7]['start'] + 7)
    for a, z in db.execute('SELECT start,end FROM read_ranges'):
        assert not (a < pages[3]['end'] and z > pages[3]['start'])
    assert db.execute('SELECT count(*) FROM ai_explanations').fetchone()[0] == 0
finally:
    db.close()


def amber_pixels(path, box):
    with Image.open(path) as image:
        region = image.convert('RGB').crop(box)
        return sum(245 <= r <= 252 and 225 <= g <= 236 and 180 <= b <= 196
                   for r, g, b in region.getdata())


old = amber_pixels(root / 'older-highlight.png', (100, 130, 800, 600))
deleted = amber_pixels(root / 'portrait-without-deleted-highlight.png', (40, 130, 353, 700))
assert old > 100, old
assert deleted == 0, deleted
result = {'verified': True, 'sourceSha256': digest, 'fitLayouts': 6,
          'olderHighlightAmberPixels': old, 'deletedHighlightAmberPixels': deleted,
          'remainingSourceHighlights': 50, 'unreadGapPreserved': True,
          'realRequests': 0}
(root / 'independent-adaptive-audit.json').write_text(json.dumps(result, indent=2), encoding='utf-8')
print(json.dumps(result))
