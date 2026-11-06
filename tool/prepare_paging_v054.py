"""Create a fresh, owned 20M-unit source for the bounded paging workload."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3

p = argparse.ArgumentParser()
p.add_argument('--output', type=Path, required=True)
p.add_argument('--synthetic-source', type=Path, required=True)
a = p.parse_args()
root, source = a.output.resolve(), a.synthetic_source.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v054-paging')
assert not root.exists()
seed = json.loads((source / 'report.json').read_text(encoding='utf-8'))
assert seed['verified'] and seed['units'] == 20000000 and seed['realRequests'] == 0
root.mkdir()
(root / 'originals').mkdir()
original = root / 'originals/probe.txt'
shutil.copyfile(source / 'originals/navigation-20m.txt', original)
with original.open('rb') as stream:
    digest = hashlib.file_digest(stream, 'sha256').hexdigest()
assert original.stat().st_size == 56800000
assert digest == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
with closing(sqlite3.connect((source / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as old, closing(sqlite3.connect(root / 'reader.sqlite')) as db:
    old.backup(db)
    assert db.execute('PRAGMA user_version').fetchone() == (12,)
    assert db.execute('SELECT count(*) FROM books').fetchone() == (1,)
    tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    for name in ['idea_runs', 'ideas', 'ai_explanations', 'ai_drafts', 'api_profiles', 'chapter_undo', 'chapter_undo_meta', 'reading_visits', 'read_ranges', 'quotes', 'reading_marks']:
        if name in tables:
            db.execute('DELETE FROM ' + name)
    db.execute('UPDATE books SET title=?,path=? WHERE id=1', ('两千万字符固定分页', str(original)))
    db.execute('DELETE FROM chapters WHERE book_id=1')
    db.execute('INSERT INTO chapters VALUES(1,0,?,?,0,20000000)', ('超长单章', ''))
    db.execute('UPDATE reading_state SET source_offset=0,font_size=22,chapter_ordinal=0 WHERE book_id=1')
    db.execute('UPDATE book_library SET trashed=0,sort_key=0 WHERE book_id=1')
    db.execute('INSERT OR REPLACE INTO reading_options VALUES(1,?)', (json.dumps({'experience': {'autoEnabled': False}, 'textFilters': []}),))
    db.commit()
marker = {'synthetic': True, 'schema': 12, 'books': 1, 'largeBookUnits': 20000000,
          'realRequests': 0, 'cycles': 4, 'pagingOnly': True,
          'sourceSha256': digest, 'sourceBytes': original.stat().st_size,
          'fixture': str(root)}
(root / 'memory-probe-input.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'root': str(root), 'units': 20000000, 'sourceSha256': digest}))
