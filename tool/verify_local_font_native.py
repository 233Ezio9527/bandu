"""Independently inspect an owned synthetic native font/chrome scenario."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import struct
import tempfile

from PIL import Image

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = args.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('font-v040-')
assert root.parent.name == 'integration' and root.parent.parent.name == 'artifacts'
assert not (root / 'error.txt').exists()
result = json.loads((root / 'result.json').read_text(encoding='utf-8'))
assert result['version'] == '0.40.0' and result['schema'] == 24
assert result['syntheticOnly'] and result['realApiRequests'] == 0
for flag in ('engineRegistered', 'readerStateRetained', 'perBookChrome', 'explicitPickerVerified'):
    assert result[flag]
font = (Path(__file__).resolve().parent.parent / 'assets/fonts/BanduReportSC-Regular.ttf').read_bytes()
digest = hashlib.sha256(font).hexdigest()
assert result['fontSha256'] == digest and result['fontId'] == 'local:' + digest
assert result['family'] == 'BanduLocal_' + digest
assert result['fontBytes'] == result['admittedBytes'] == len(font) < 32 * 1024 * 1024
selected = result['selectedSource']
texts = {}


def check(path, portable=False):
    db = sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone() == (24,)
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        assert db.execute('SELECT id,name,bytes FROM local_fonts').fetchall() == [(result['fontId'], '自选阅读字体.ttf', font)]
        assert db.execute('SELECT count(*) FROM books').fetchone() == (2,)
        for table in ('ai_usage_attempts', 'ai_explanations', 'api_profiles'):
            assert db.execute(f'SELECT count(*) FROM {table}').fetchone() == (0,)
        assert db.execute('SELECT book_id,start,end,body FROM quotes').fetchall() == [tuple(selected)]
        for book, units, source in db.execute('SELECT id,units,path FROM books ORDER BY id'):
            text = ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,)))
            assert len(text.encode('utf-16-le')) // 2 == units
            if portable:
                assert source == f'originals/{book}.txt'
            if book == selected[0]:
                assert hashlib.sha256(text.encode('utf-8')).hexdigest() == result['canonicalSha256Utf8']
                assert text.encode('utf-16-le')[selected[1]*2:selected[2]*2].decode('utf-16-le') == selected[3]
                options = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=?', (book,)).fetchone()[0])
                assert options['font'] == result['fontId'] and options['experience']['chromeHidden'] is True
            else:
                options = db.execute('SELECT config FROM reading_options WHERE book_id=?', (book,)).fetchone()
                assert options is None or json.loads(options[0]).get('font', 'sans') == 'sans'
            texts[book] = text
    finally:
        db.close()


check(root / 'reader.sqlite')
restored = Path(result['restoredDirectory'])
assert restored.parent.name == 'restored-libraries' and restored.parent.parent.name == root.name
restored = root / 'restored-libraries' / restored.name
assert (restored / 'validated.json').is_file() and not (restored / 'secrets').exists()
check(restored / 'reader.sqlite')
for book, text in texts.items():
    assert (restored / f'originals/{book}.txt').read_text(encoding='utf-8') == text
snapshot = Path(result['legacySnapshot'])
assert snapshot.parent.name == 'migration-backups' and snapshot.parent.parent.name == root.name
db = sqlite3.connect((root / 'migration-backups' / snapshot.name).as_uri() + '?mode=ro', uri=True)
try:
    assert db.execute('PRAGMA user_version').fetchone() == (23,)
    assert db.execute("SELECT name FROM sqlite_master WHERE name='local_fonts'").fetchall() == []
    for book, text in texts.items():
        assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,))) == text
finally:
    db.close()


def header(stream):
    size, = struct.unpack('<I', stream.read(4))
    assert 2 <= size <= 8192
    return json.loads(stream.read(size).decode('utf-8'))


backup = Path(result['backup'])
assert backup.parent.name == 'backup' and backup.parent.parent.name == root.name
with (root / 'backup' / backup.name).open('rb') as stream, tempfile.TemporaryDirectory(prefix='font-audit-', dir=root) as temp:
    assert stream.read(8) == b'BANDU01\n'
    meta = header(stream)
    assert meta['schema'] == 24 and meta['books'] == 2 and meta['secrets'] is False
    names = set()
    while True:
        entry = header(stream)
        if 'end' in entry:
            assert entry['end'] == len(names) == 3 and not stream.read(1)
            break
        name = entry['name']
        assert name not in names and name in {'reader.sqlite', *(f'originals/{b}.txt' for b in texts)}
        assert 0 < entry['length'] < 64 * 1024 * 1024
        data = stream.read(entry['length'])
        assert len(data) == entry['length'] and hashlib.sha256(data).hexdigest() == entry['sha256']
        names.add(name)
        if name == 'reader.sqlite':
            path = Path(temp) / name
            path.write_bytes(data)
            check(path, portable=True)
        else:
            assert data.decode('utf-8') == texts[int(Path(name).stem)]
images = {}
for name in ('system-reader', 'font-preview', 'font-reader', 'collapsed-reader'):
    path = root / f'{name}.png'
    picture = Image.open(path)
    picture.load()
    assert picture.width >= 1000 and picture.height >= 600
    images[path.name] = hashlib.sha256(path.read_bytes()).hexdigest()
assert images['system-reader.png'] != images['font-reader.png']
audit = {'verified': True, 'root': str(root), 'schema': 24, 'fontBytes': len(font),
         'fontSha256': digest, 'engineRegistrationReported': True,
         'canonicalSelectionAndSourcePreserved': True, 'perBookPreferencesVerified': True,
         'backupAndInspectedRestoreVerified': True, 'schema23SnapshotVerified': True,
         'realApiRequests': 0, 'credentialsExcluded': True, 'images': images, 'visualReviewRequired': True}
assert not args.output.exists()
args.output.write_text(json.dumps(audit, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(audit, ensure_ascii=False))
