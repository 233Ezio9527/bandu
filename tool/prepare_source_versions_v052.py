"""Copy only the trusted synthetic seed into a fresh owned D: memory root."""
import argparse
import hashlib
import json
import shutil
import sqlite3
from contextlib import closing
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('--output', type=Path, required=True)
p.add_argument('--synthetic-source', type=Path, required=True)
a = p.parse_args()
root, source = a.output.resolve(), a.synthetic_source.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v052-source-versions')
metadata = json.loads((source / 'report.json').read_text(encoding='utf-8'))
assert metadata['verified'] and metadata['units'] == 20000000 and metadata['realRequests'] == 0
assert not root.exists()
root.mkdir()
(root / 'originals').mkdir()
original = root / 'originals/probe.txt'
shutil.copyfile(source / 'originals/navigation-20m.txt', original)
with original.open('rb') as stream:
    digest = hashlib.file_digest(stream, 'sha256').hexdigest()
assert original.stat().st_size == 56800000 and digest == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
with closing(sqlite3.connect((source / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as old, closing(sqlite3.connect(root / 'reader.sqlite')) as db:
    old.backup(db)
    assert db.execute('PRAGMA user_version').fetchone() == (12,)
    assert db.execute('SELECT count(*) FROM books').fetchone() == (1,)
    tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    for name in ['idea_runs', 'ideas', 'ai_explanations', 'ai_drafts', 'api_profiles', 'chapter_undo', 'chapter_undo_meta', 'reading_visits', 'read_ranges', 'quotes', 'reading_marks']:
        if name in tables:
            db.execute('DELETE FROM ' + name)
    db.execute('UPDATE books SET title=?,path=? WHERE id=1', ('低内存原书更新', str(original)))
    db.execute('UPDATE reading_state SET source_offset=26902,font_size=22,chapter_ordinal=0 WHERE book_id=1')
    db.execute('UPDATE book_library SET trashed=0,sort_key=0 WHERE book_id=1')
    db.execute('INSERT OR REPLACE INTO reading_options VALUES(1,?)', (json.dumps({'experience': {'autoEnabled': False}, 'textFilters': []}),))
    db.execute('INSERT INTO read_ranges(book_id,start,end) VALUES(1,0,40)')
    db.commit()
(root / 'original-before.json').write_text(json.dumps({'bytes': 56800000, 'sha256': digest, 'measuredBeforeDiagnosticAppStarted': True}), encoding='utf-8')
marker = {'synthetic': True, 'schema': 12, 'books': 1, 'largeBookUnits': 20000000, 'realRequests': 0, 'cycles': 4, 'sourceVersionsOnly': True, 'fixture': str(root)}
(root / 'memory-probe-input.json').write_text(json.dumps(marker, indent=2), encoding='utf-8')
print(json.dumps(marker))
