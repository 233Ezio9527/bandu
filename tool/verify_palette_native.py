"""Audit only the owned, offline native 0.30 reading-palette fixture."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('palette-v030-')
evidence = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
assert evidence['verified'] and evidence['schema'] == 18 and evidence['realApiCalls'] == 0
assert evidence['physicalTouchTested'] is False and evidence['reopenedSettingsPreserved']
assert not (root / 'error.txt').exists()
assert evidence['sourcePositionBefore'] > 200
assert abs(evidence['sourcePositionAfter'] - evidence['sourcePositionBefore']) <= evidence['maxAnchorDriftUnits'] == 120
with sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True) as db:
    assert db.execute('PRAGMA user_version').fetchone() == (18,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    for book, filename, fingerprint in (
            (evidence['book'], 'book-1.txt', evidence['sourceSha256']),
            (evidence['secondBook'], 'book-2.txt', evidence['secondSha256'])):
        original = root / 'originals' / filename
        with original.open('rb') as stream:
            assert hashlib.file_digest(stream, 'sha256').hexdigest() == fingerprint
        text = original.read_text(encoding='utf-8')
        assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,))) == text
        assert db.execute('SELECT units FROM books WHERE id=?', (book,)).fetchone()[0] == len(text.encode('utf-16-le')) // 2
    config = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=?', (evidence['book'],)).fetchone()[0])
    assert config['foreground'] == 0xffdfe4e0 and config['background'] == 0xff181c20
    assert config['firstLineIndent'] == 2
    assert all(config.get(key) == value for key, value in evidence['settings'].items())
    second = db.execute('SELECT config FROM reading_options WHERE book_id=?', (evidence['secondBook'],)).fetchone()
    second = json.loads(second[0]) if second else {}
    assert second.get('foreground', 0) == second.get('background', 0) == 0
    assert second.get('firstLineIndent', -1) == -1
    quote, = db.execute('SELECT start,end,body FROM quotes WHERE book_id=?', (evidence['book'],)).fetchall()
    original = (root / 'originals/book-1.txt').read_text(encoding='utf-8').encode('utf-16-le')
    assert quote[:2] == (80, 90) and quote[2] == original[160:180].decode('utf-16-le')
    assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone() == (0,)
for name in ('night-reader', 'second-book-default', 'night-reopened'):
    file = root / f'{name}.png'
    assert file.stat().st_size > 1000 and file.read_bytes()[:8] == b'\x89PNG\r\n\x1a\n'
result = {'verified': True, 'originalAndCanonicalTextPreserved': True,
          'paletteAndIndentPersistedPerBook': True, 'secondBookDefaultsPreserved': True,
          'reopenedSettingsPreserved': True, 'quotePreserved': True,
          'anchorDriftUnits': abs(evidence['sourcePositionAfter'] - evidence['sourcePositionBefore']),
          'realApiCalls': 0, 'nativeScreenshots': 3, 'physicalTouchTested': False}
output = root / 'audit.json'
assert not output.exists()
output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
