"""Independent SQLite/source audit of the owned native PDF mode test."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3


def utf16_length(value):
    return len(value.encode('utf-16-le')) // 2


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    parser.add_argument('--fixture', type=Path, default=Path('test/fixtures/pdf/mixed.pdf'))
    args = parser.parse_args()
    root = args.directory.resolve()
    report = json.loads((root / 'report.json').read_text(encoding='utf-8'))
    assert report['verified'] and report['realRequests'] == 0
    assert report['sourcePages'] == 8 and report['singleViewPages'] == 1
    assert report['scannedPageBookmark'] and report['unreadGapPreserved']
    for key in ('page', 'fraction', 'xFraction', 'zoomRatio'):
        assert abs(report['anchor'][key] - report['reopenedAnchor'][key]) < .0001
    db = sqlite3.connect(f'{(root / "reader.sqlite").as_uri()}?mode=ro', uri=True)
    db.row_factory = sqlite3.Row
    try:
        assert db.execute('PRAGMA user_version').fetchone()[0] == 15
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        book = db.execute("SELECT * FROM books WHERE kind='pdf'").fetchone()
        # The drive alias used during native testing no longer exists. Resolve
        # the immutable source by its generated basename inside this fixture.
        source = root / 'originals' / Path(book['path'].replace('\\', '/')).name
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        assert digest == hashlib.sha256(args.fixture.read_bytes()).hexdigest()
        pages = db.execute('SELECT * FROM pdf_pages WHERE book_id=? ORDER BY ordinal', (book['id'],)).fetchall()
        assert len(pages) == 8
        assert pages[4]['start'] == pages[4]['end']
        selected = report['selectedSource']
        assert selected == [pages[3]['start'], pages[3]['start'] + 7]
        blocks = db.execute('SELECT start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (book['id'],)).fetchall()
        cursor = 0
        for block in blocks:
            assert block['start'] == cursor
            cursor += utf16_length(block['body'])
        assert cursor == book['units']
        marks = db.execute('SELECT * FROM page_bookmarks WHERE book_id=?', (book['id'],)).fetchall()
        assert len(marks) == 1 and marks[0]['page'] == 4 and marks[0]['kind'] == 'pdf'
        assert json.loads(marks[0]['anchor'])['page'] == 4
        assert marks[0]['label'] == '扫描页书签' and marks[0]['note'] == '不需要 OCR 也能保存'
        config = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=?', (book['id'],)).fetchone()[0])
        assert config['pdfReading'] == {'mode': 'paged', 'fit': 'page'}
        assert db.execute('SELECT count(*) FROM ai_explanations').fetchone()[0] == 0
        print(json.dumps({'verified': True, 'schema': 15, 'pages': 8,
                          'sourceSha256': digest, 'canonicalUnits': cursor,
                          'scannedBookmarkSourcePage': 5,
                          'savedAndReopenedAnchorsAgree': True}, ensure_ascii=False))
    finally:
        db.close()


if __name__ == '__main__':
    main()
