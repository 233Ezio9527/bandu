"""Audit synthetic native paging evidence without opening any user library."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3
import zipfile

p = argparse.ArgumentParser()
p.add_argument('--workspace', type=Path, required=True)
p.add_argument('--text-root', type=Path, required=True)
p.add_argument('--image-root', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
workspace, text_root, image_root = map(Path.resolve, [a.workspace, a.text_root, a.image_root])
assert workspace.drive.upper() == 'D:' and workspace.name == 'bandu-build-v026-1750'
assert text_root.is_relative_to(workspace / 'artifacts/integration') and text_root.name.startswith('paging-v054-')
assert image_root.is_relative_to(workspace / 'artifacts/integration') and image_root.name.startswith('paging-images-v054-')
assert not a.output.exists()
def read(root):
    data = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
    assert data['verified'] and data['synthetic'] and data['realRequests'] == 0
    assert not (root / 'error.txt').exists()
    return data
def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()
text, images = read(text_root), read(image_root)
source = (text_root / 'novel.txt').read_text(encoding='utf-8')
raw = source.encode('utf-16-le')
start, end = text['selection']
quote = raw[start * 2:end * 2].decode('utf-16-le')
assert quote == text['quote'] and '\n\n' in quote
assert digest(text_root / 'novel.txt') == text['sourceSha256']
assert hashlib.sha256(quote.encode('utf-8')).hexdigest() == text['quoteSha256']
assert len(text['pages']) == 12 and all(b > a for a, b in zip([0] + text['pages'], text['pages']))
assert text['pages'][-1] > 4096
assert abs(text['beforeClose'] - text['reopened']) < 100
for root in [text_root, image_root]:
    with closing(sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone() == (28,)
        assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM books').fetchone() == (1,)
        options = json.loads(db.execute('SELECT config FROM reading_options').fetchone()[0])
        assert options['experience']['readingMode'] == 'paged'
        if root == text_root:
            assert db.execute('SELECT start,end,body FROM quotes').fetchone() == (start, end, quote)
            actual, offset = bytearray(), 0
            for begin, body in db.execute('SELECT start,body FROM blocks ORDER BY ordinal'):
                assert begin == offset
                data = body.encode('utf-16-le')
                actual.extend(data)
                offset += len(data) // 2
            assert bytes(actual) == raw
            assert db.execute('SELECT units FROM books').fetchone() == (len(raw) // 2,)
            assert db.execute('SELECT font_size FROM reading_state').fetchone() == (22.0,)
        else:
            assert db.execute('SELECT units,blocks FROM books').fetchone() == (0, 0)
            assert db.execute('SELECT count(*) FROM read_ranges').fetchone() == (0,)
            assert db.execute('SELECT count(*) FROM chapters').fetchone() == (1,)
            assert db.execute('SELECT count(*) FROM epub_runs WHERE image IS NOT NULL').fetchone() == (3,)
            original = list((root / 'originals').glob('*.epub'))
            assert len(original) == 1
            assert db.execute('SELECT sha256 FROM original_fingerprints').fetchone() == (digest(original[0]),)
            with zipfile.ZipFile(original[0]) as z:
                assert z.testzip() is None
                for i in range(3):
                    name = f'OEBPS/Images/page{i}.png'
                    assert hashlib.sha256(z.read(name)).hexdigest() == digest(workspace / f'test/fixtures/visual-anchors/page{i}.png')
assert images['units'] == images['readUnits'] == 0
assert {v['resource'] for v in images['visited']} == {f'OEBPS/Images/page{i}.png' for i in range(3)}
for previous, current in zip(images['visited'], images['visited'][1:]):
    assert current['offset'] == previous['offset'] == 0
    if current['resource'] == previous['resource']:
        assert current['fraction'] > previous['fraction']
screens = [text_root / name for name in ['01-first-page.png', '02-turned-page.png', '03-selection-reflow.png', '04-reopened.png']]
screens.append(image_root / '01-image-paging.png')
assert all(path.stat().st_size > 1000 and path.read_bytes()[:8] == b'\x89PNG\r\n\x1a\n' for path in screens)
result = {'verified': True, 'textRoot': str(text_root), 'imageRoot': str(image_root),
          'realRequests': 0, 'forwardPages': 12, 'canonicalQuoteVerified': True,
          'pureImageReadUnits': 0, 'distinctImageSources': 3,
          'screenshots': {str(path): digest(path) for path in screens},
          'limits': 'Windows Profile software rendering; physical Android and FPS not measured.'}
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
