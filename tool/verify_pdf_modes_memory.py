"""Audit that the complete-app memory run actually exercised both PDF modes."""
import argparse
import json
import sqlite3
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
marker = json.loads((root / 'pdf-probe-input.json').read_text(encoding='utf-8-sig'))
report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert report['verified'] and report['alternateModes'] and marker['alternateModes']
assert report['requests'] == 0 and report['libraryClosedBeforeReport']
readers = [phase for phase in report['phases'] if phase['name'].startswith('reader-')]
jumps = [phase for phase in report['phases'] if phase['name'].startswith('jump-')]
assert len(readers) == 30 and len(jumps) == 60
seen = set()
for phase in readers + jumps:
    cycle, book = phase['cycle'], phase['book']
    expected = 'paged' if (cycle // 2) % 2 else 'scroll'
    assert phase['readingMode'] == expected
    assert book == cycle % 2 + 1
    pages = marker['books'][book - 1]['pages']
    assert phase['displayPages'] == (1 if expected == 'paged' else pages)
    assert phase['cachedTextPages'] <= 18
    assert phase['cachedTextEstimatedBytes'] <= 12 * 1024 * 1024
    seen.add((book, expected))
assert seen == {(1, 'scroll'), (1, 'paged'), (2, 'scroll'), (2, 'paged')}
if marker.get('highlightStress'):
    assert report['highlightStress']
    seeded = [p for p in report['phases'] if p['name'].startswith('highlight-seeded-')]
    assert len(seeded) == 2 and all(p['savedHighlights'] == 5000 for p in seeded)
    assert all(p['savedHighlightRectangles'] > 0 for p in readers[:2])
    assert any(p['savedHighlightRectangles'] > 0 and p['readingMode'] == 'paged' for p in readers)
    db = sqlite3.connect(f'{(root / "reader.sqlite").as_uri()}?mode=ro', uri=True)
    try:
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        assert db.execute('SELECT book_id,count(*) FROM quotes GROUP BY book_id ORDER BY book_id').fetchall() == [(1, 5000), (2, 5000)]
        assert db.execute('SELECT count(*) FROM reading_marks').fetchone()[0] == 10000
        assert db.execute('SELECT count(*) FROM quotes q LEFT JOIN reading_marks m ON m.quote_id=q.id WHERE m.id IS NULL').fetchone()[0] == 0
        groups = db.execute('SELECT book_id,start,end,body,count(*) FROM quotes GROUP BY book_id,start,end,body').fetchall()
        assert len(groups) == 6 and sum(row[4] for row in groups) == 10000
        for book, a, z, body, count in groups:
            start, canonical = db.execute('SELECT start,body FROM blocks WHERE book_id=? AND start<=? ORDER BY start DESC LIMIT 1', (book, a)).fetchone()
            raw = canonical.encode('utf-16-le')
            assert raw[(a-start)*2:(z-start)*2].decode('utf-16-le') == body
    finally:
        db.close()
print(json.dumps({'verified': True, 'readerCycles': 30, 'distantJumps': 60,
                  'bothBooksUsedBothModes': True, 'singleViewPageCount': 1,
                  'savedHighlightsVerified': 10000 if marker.get('highlightStress') else 0,
                  'realRequests': 0}))
