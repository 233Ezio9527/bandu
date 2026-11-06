"""Independent complete-text oracle for owned pressure PDFs after native scans.

The authoring strings are known independently of Dart/PDFium/SQLite extraction;
the source PDFs also have a separate pypdf/JPEG audit. This catches reordered,
skipped or duplicated text across every 64-page document rotation.
"""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('--root', required=True)
args = parser.parse_args()
root = Path(args.root).resolve()
marker = json.loads((root / 'pdf-probe-input.json').read_text(encoding='utf-8-sig'))
assert marker['synthetic'] and marker['realRequests'] == 0
database = sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)
checked = []
try:
    assert database.execute('pragma integrity_check').fetchone() == ('ok',)
    assert not list(database.execute('pragma foreign_key_check'))
    for id, source, pages, indexed, units, blocks, status in database.execute('select book_id,source_path,pages,indexed,units,blocks,status from pdf_documents order by book_id'):
        assert status == 'complete' and pages == indexed
        assert pages == marker['books'][id - 1]['pages']
        rows = iter(database.execute('select start,body from blocks where book_id=? order by ordinal', (id,)))
        cursor, saved_blocks, buffer = 0, 0, ''
        full = hashlib.sha256()
        for ordinal, start, end, sha in database.execute('select ordinal,start,end,hash from pdf_pages where book_id=? order by ordinal', (id,)):
            assert ordinal >= 0 and start == cursor
            n = ordinal + 1
            lines = [f'PDF PRESSURE SOURCE PAGE {n} OF {pages}'] + [f'Page {n} line {line:02}: The fox remembers the bridge, the river and the stars. Selection keeps exact source offsets.' for line in range(1, 13)]
            text = '\n'.join(lines)
            canonical = text + '\n'
            assert end == start + len(text)
            assert sha == hashlib.sha256(text.encode('utf-8')).hexdigest(), (id, ordinal)
            while len(buffer) < len(canonical):
                offset, body = next(rows)
                assert offset == cursor + len(buffer)
                buffer += body
                saved_blocks += 1
            assert buffer[:len(canonical)] == canonical, (id, ordinal)
            buffer = buffer[len(canonical):]
            cursor += len(canonical)
            full.update(canonical.encode('utf-8'))
        assert not buffer and next(rows, None) is None and cursor == units and saved_blocks == blocks
        assert database.execute('select count(*) from pdf_pages where book_id=?', (id,)).fetchone() == (pages,)
        checked.append({'bookId': id, 'pages': pages, 'units': units, 'blocks': blocks, 'canonicalSha256': full.hexdigest()})
    assert len(checked) == len(marker['books']) == 2
finally:
    database.close()
result = {'verified': True, 'allPagesChecked': sum(b['pages'] for b in checked), 'books': checked, 'source': 'Independent known authoring strings, every page and canonical block; native library read-only'}
(root / 'text-independent-audit.json').write_text(json.dumps(result, indent=2), encoding='utf-8')
print(json.dumps(result))
