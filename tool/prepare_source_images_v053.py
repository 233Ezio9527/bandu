"""Fresh owned synthetic workload: trusted 20M text plus unique tail and 64 images."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import random
import shutil
import sqlite3
import zipfile

from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('--output', type=Path, required=True)
p.add_argument('--synthetic-source', type=Path, required=True)
a = p.parse_args()
root, source = a.output.resolve(), a.synthetic_source.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v053-source-images')
assert not root.exists()
seed = json.loads((source / 'report.json').read_text(encoding='utf-8'))
assert seed['verified'] and seed['units'] == 20000000 and seed['realRequests'] == 0
root.mkdir()
(root / 'originals').mkdir()
original = root / 'originals/probe.txt'
shutil.copyfile(source / 'originals/navigation-20m.txt', original)
with original.open('rb') as stream:
    seed_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
assert original.stat().st_size == 56800000 and seed_hash == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
tail = '\n唯一书尾定位标记·BANDU053·大文件全量扫描验证。\n'
units = len(tail.encode('utf-16-le')) // 2
with original.open('ab') as stream:
    stream.write(tail.encode('utf-8'))
with original.open('rb') as stream:
    raw_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
with closing(sqlite3.connect((source / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as old, closing(sqlite3.connect(root / 'reader.sqlite')) as db:
    old.backup(db)
    assert db.execute('PRAGMA user_version').fetchone() == (12,)
    assert db.execute('SELECT count(*) FROM books').fetchone() == (1,)
    tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    for name in ['idea_runs', 'ideas', 'ai_explanations', 'ai_drafts', 'api_profiles', 'chapter_undo', 'chapter_undo_meta', 'reading_visits', 'read_ranges', 'quotes', 'reading_marks']:
        if name in tables:
            db.execute('DELETE FROM ' + name)
    ordinal, body = db.execute('SELECT ordinal,body FROM blocks WHERE book_id=1 ORDER BY ordinal DESC LIMIT 1').fetchone()
    db.execute('UPDATE blocks SET body=? WHERE book_id=1 AND ordinal=?', (body + tail, ordinal))
    db.execute('UPDATE books SET title=?,path=?,units=units+? WHERE id=1', ('低内存原书更新', str(original), units))
    db.execute('UPDATE chapters SET end=end+? WHERE book_id=1 AND end=20000000', (units,))
    db.execute('UPDATE reading_state SET source_offset=26902,font_size=22,chapter_ordinal=0 WHERE book_id=1')
    db.execute('UPDATE book_library SET trashed=0,sort_key=0 WHERE book_id=1')
    db.execute('INSERT OR REPLACE INTO reading_options VALUES(1,?)', (json.dumps({'experience': {'autoEnabled': False}, 'textFilters': []}),))
    db.execute('INSERT INTO read_ranges(book_id,start,end) VALUES(1,0,40)')
    db.commit()
(root / 'original-before.json').write_text(json.dumps({'bytes': original.stat().st_size,
    'sha256': raw_hash, 'seedBytes': 56800000, 'seedSha256': seed_hash, 'uniqueTail': tail,
    'measuredBeforeDiagnosticAppStarted': True}, ensure_ascii=False), encoding='utf-8')
images = []
archive = root / 'many-images.epub'
with zipfile.ZipFile(archive, 'w', compression=zipfile.ZIP_STORED) as z:
    z.writestr('mimetype', 'application/epub+zip')
    z.writestr('META-INF/container.xml', '<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>')
    for n in range(64):
        name = f'Images/image{n:03}.png'
        im = Image.frombytes('RGB', (768, 1024), random.Random(53000 + n).randbytes(768 * 1024 * 3))
        with z.open('OEBPS/' + name, 'w') as output:
            im.save(output, format='PNG', compress_level=1)
        im.close()
        images.append(name)
    entries = ''.join(f'<item id="i{n}" href="{name}" media-type="image/png"/>' for n, name in enumerate(images))
    z.writestr('OEBPS/content.opf', '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>64 distinct synthetic images</dc:title><dc:identifier id="id">synthetic-053</dc:identifier></metadata><manifest><item id="chapter" href="Text/all.xhtml" media-type="application/xhtml+xml"/>' + entries + '</manifest><spine><itemref idref="chapter"/></spine></package>')
    z.writestr('OEBPS/Text/all.xhtml', '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Synthetic</title></head><body>' + ''.join(f'<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../{name}"/></svg>' for name in images) + '</body></html>')
with archive.open('rb') as stream:
    image_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
marker = {'imageArchiveSha256': image_hash, 'imageArchiveBytes': archive.stat().st_size, 'synthetic': True, 'schema': 12, 'books': 1, 'largeBookUnits': 20000000 + units,
    'realRequests': 0, 'cycles': 4, 'sourceVersionsOnly': True, 'fullSourceScan': True,
    'uniqueTail': tail, 'manyImages': True, 'imageCount': 64, 'fixture': str(root)}
(root / 'memory-probe-input.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'root': str(root), 'oldUnits': marker['largeBookUnits'],
    'distinctImages': 64, 'imageArchiveBytes': archive.stat().st_size}))
