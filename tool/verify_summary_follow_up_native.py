"""Independently audit owned summary-branch, PDF, archive and restored evidence."""
import argparse
import hashlib
import json
import sqlite3
import struct
import tempfile
from contextlib import closing
from pathlib import Path, PureWindowsPath

from PIL import Image
from pypdf import PdfReader

p = argparse.ArgumentParser()
p.add_argument('root', type=Path)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.root.resolve()
assert root.drive.upper() == 'D:' and root.parent.name == 'integration'
assert root.name.startswith('summary-follow-v047-')
r = json.loads((root / 'report.json').read_text(encoding='utf-8'))
assert r['verified'] and r['syntheticOnly'] and r['realApiRequests'] == 0
assert r['syntheticStreamRequests'] == 2 and r['originalPreserved'] and r['manualInputPreserved']
assert r['sourceBytes'] == 56800000 and r['sourceUnits'] == 20000000
assert r['sourceSha256'] == '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'


def owned(stored):
    parts = PureWindowsPath(stored).parts
    suffix = parts[parts.index(root.name) + 1:]
    assert all(s not in ('.', '..') and ':' not in s for s in suffix)
    result = root.joinpath(*suffix).resolve()
    assert result.is_relative_to(root)
    return result


def sha(file):
    with file.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def check(file, portable=False):
    with closing(sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)) as db:
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA cache_size=-4096')
        assert tuple(db.execute('PRAGMA user_version').fetchone()) == (26,)
        assert tuple(db.execute('PRAGMA quick_check').fetchone()) == ('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []
        assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 1
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()[0] == 2
        state = db.execute('SELECT source_offset,font_size FROM reading_state').fetchone()
        assert tuple(state) == (26902, 22)
        quote = db.execute('SELECT start,end,body FROM quotes').fetchone()
        assert tuple(quote)[:2] == (0, 20)
        assert len(quote['body'].encode('utf-16-le')) // 2 == 20
        digest, offset, ordinal = hashlib.sha256(), 0, 0
        for n, start, body in db.execute('SELECT ordinal,start,body FROM blocks ORDER BY ordinal'):
            assert n == ordinal and start == offset
            digest.update(body.encode('utf-8'))
            offset += len(body.encode('utf-16-le')) // 2
            ordinal += 1
        assert offset == 20000000 and digest.hexdigest() == r['sourceSha256']
        identity = db.execute('SELECT bytes,sha256 FROM original_fingerprints').fetchone()
        assert tuple(identity) == (56800000, r['sourceSha256'])
        if portable:
            assert db.execute('SELECT path FROM books').fetchone()[0] == f"originals/{r['bookId']}.txt"
        runs = {row['id']: dict(row) for row in db.execute('SELECT * FROM idea_runs')}
        assert set(runs) == {r['rootId'], r['childId']}
        parent, child = runs[r['rootId']], runs[r['childId']]
        assert parent['parent_id'] is None and child['parent_id'] == parent['id']
        assert parent['kind'] == child['kind'] == 'summary'
        assert parent['status'] == child['status'] == 'complete'
        edit = dict(db.execute('SELECT * FROM idea_summary_edits').fetchone())
        snap = json.loads(child['snapshot'])
        assert snap['context'] == [parent['id']] and not snap['omitted']
        assert snap['summaryEdit'] == {'id': edit['id'], 'run': edit['run_id'],
                                       'body': edit['body'], 'created': edit['created']}
        assert edit['id'] == r['editId'] and edit['run_id'] == parent['id']
        note = dict(db.execute('SELECT * FROM ideas').fetchone())
        assert snap['notes'] == json.loads(parent['snapshot'])['notes']
        assert snap['notes'][0]['body'] == note['body']
        draft = json.loads(db.execute('SELECT body FROM idea_drafts WHERE name=?',
                                     (f"summary:{r['bookId']}",)).fetchone()[0])
        assert draft == {'format': 'bandu-summary-reply-v1', 'text': r['draftText'],
                         'parent': child['id'], 'edit': None}
        return parent, child, edit, note


assert sha(owned(r['source'])) == r['sourceSha256']
parent, child, edit, note = check(root / 'reader.sqlite')
assert check(owned(r['restored']) / 'reader.sqlite') == (parent, child, edit, note)
md = owned(r['markdown']).read_text(encoding='utf-8')
export = json.loads(owned(r['json']).read_text(encoding='utf-8'))
assert len(export['runs']) == 2
assert {row['id']: row['snapshot'] for row in export['runs']} == {
    parent['id']: parent['snapshot'], child['id']: child['snapshot']}
assert edit['body'] in md and f"本次采用的读者整理稿 #{edit['id']}" in md
assert note['body'] in md and child['question'] in md
pdf = owned(r['pdf'])
pages = PdfReader(pdf).pages
text = ''.join(''.join((page.extract_text() or '').split()) for page in pages)
for body in [parent['content'], child['content'], child['question'], edit['body'], note['body'],
             f"分支AI前文#{parent['id']}", f"本次采用的读者整理稿#{edit['id']}（主观编辑）"]:
    assert ''.join(body.split()) in text, body


def header(stream):
    size, = struct.unpack('<I', stream.read(4))
    assert 2 <= size <= 8192
    return json.loads(stream.read(size))


with owned(r['backup']).open('rb') as stream, tempfile.TemporaryDirectory(
        dir=root, prefix='summary-follow-audit-') as temp:
    assert stream.read(8) == b'BANDU01\n'
    meta = header(stream)
    assert meta['schema'] == 26 and meta['secrets'] is False
    seen = set()
    while True:
        item = header(stream)
        if 'end' in item:
            assert item['end'] == len(seen)
            break
        name = item['name']
        assert name in {'reader.sqlite', f"originals/{r['bookId']}.txt"} and name not in seen
        target = Path(temp) / ('reader.sqlite' if name == 'reader.sqlite' else 'source.txt')
        digest, remaining = hashlib.sha256(), item['length']
        with target.open('xb') as output:
            while remaining:
                chunk = stream.read(min(65536, remaining))
                assert chunk
                output.write(chunk)
                digest.update(chunk)
                remaining -= len(chunk)
        assert digest.hexdigest() == item['sha256']
        if name == 'reader.sqlite':
            assert check(target, portable=True) == (parent, child, edit, note)
        else:
            assert target.stat().st_size == 56800000 and digest.hexdigest() == r['sourceSha256']
        seen.add(name)
    assert stream.read() == b'' and len(seen) == 2

images = {}
for name in ['selected-manual.png', 'follow-up-answer.png', 'restored-draft.png']:
    file = root / name
    with Image.open(file) as im:
        im.load()
        assert im.width >= 1000 and im.height >= 600
    images[name] = sha(file)
result = {'verified': True, 'sourceUnits': 20000000, 'sourceBytes': 56800000,
          'branchAndManualInputPreserved': True, 'draftSelectionRestored': True,
          'rawAndAiOriginalsPreserved': True, 'quotesAndProgressPreserved': True,
          'markdownJsonPdfBackupAndRestoreVerified': True, 'pdfPages': len(pages),
          'pdfBytes': pdf.stat().st_size, 'pdfSha256': sha(pdf), 'images': images,
          'syntheticStreamRequests': 2, 'realApiRequests': 0,
          'profilePeakRssMiB': r['profilePeakRssMiB'],
          'profileIsNotReleasePrivateCommit': True, 'visualReviewRequired': True}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
