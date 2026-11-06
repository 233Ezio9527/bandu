"""Independent, streaming oracle for the Dart importer (Python stdlib only)."""
import hashlib
import json
from pathlib import Path
import sqlite3
import sys

source, database = map(Path, sys.argv[1:3])
book_id = int(sys.argv[3]) if len(sys.argv) > 3 else 1
original = hashlib.sha256()
expected = None
if source.suffix == '.json':
    expected = json.loads(source.read_text(encoding='utf-8'))
else:
    with source.open('rb') as stream:
        head = stream.read(3)
        if head != b'\xef\xbb\xbf':
            original.update(head)
        while data := stream.read(64 * 1024):
            original.update(data)
stored = hashlib.sha256()
units = 0
blocks = 0
chapter_count = 0
with sqlite3.connect('file:' + database.resolve().as_posix() + '?mode=ro', uri=True) as connection:
    cursor = connection.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (book_id,))
    while rows := cursor.fetchmany(32):
        for ordinal, offset, body in rows:
            if ordinal != blocks or offset != units:
                raise ValueError('Non-contiguous canonical block coordinates')
            stored.update(body.encode('utf-8'))
            units += len(body.encode('utf-16-le')) // 2
            blocks += 1
    if expected and expected.get('chapters'):
        end_before = 0
        chapter_cursor = connection.execute(
            'SELECT ordinal,start,end FROM chapters WHERE book_id=? ORDER BY ordinal', (book_id,))
        while rows := chapter_cursor.fetchmany(100):
            for ordinal, start, end in rows:
                if ordinal != chapter_count or start != end_before or end < start:
                    raise ValueError('Non-contiguous EPUB chapter coordinates')
                chapter_count += 1
                end_before = end
        if chapter_count != expected['chapters'] or end_before != units:
            raise ValueError('EPUB chapter metadata is incomplete')
expected_hash = expected['canonicalSha256Utf8'] if expected else original.hexdigest()
if expected_hash != stored.hexdigest() or (expected and expected['canonicalUtf16Units'] != units):
    raise ValueError('Imported text differs from original file')
print(json.dumps({'verified': True, 'source': str(source), 'database': str(database),
    'sha256': stored.hexdigest(), 'utf16Units': units, 'blocks': blocks, 'chaptersVerified': chapter_count,
    'oracle': 'Python sqlite3 cursor, 32 rows per batch, independent of Dart chunker'}, ensure_ascii=False))
