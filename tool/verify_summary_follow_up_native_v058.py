"""Audit current058 schema32 summary/native evidence; no native execution here."""
import argparse
import hashlib
import json
import sqlite3
import struct
import tempfile
from contextlib import closing
from pathlib import Path, PureWindowsPath

def validate_summary_reply_draft(draft, *, expected_text, child, book_id):
    """Require the current healthy native fixture's exact selected child identity.

    This is a pure guard, not a legacy-data migration or permission to send.
    Explicit null optional metadata is accepted like SummaryReplyDraft.decode;
    a nonnull edit stamp without an edit is always rejected.
    """
    def require(condition, message):
        if not condition:
            raise AssertionError(message)

    require(isinstance(child, dict) and
            {'id', 'book_id', 'idea_id', 'kind', 'created'} <= child.keys(),
            'Summary child identity is incomplete')
    require(type(book_id) is int and book_id > 0 and
            type(child['id']) is int and child['id'] > 0 and
            type(child['book_id']) is int and child['book_id'] == book_id and
            child['idea_id'] is None and child['kind'] == 'summary',
            'Summary child owner or kind is wrong')
    created = child['created']
    require(isinstance(created, str) and bool(created.strip()) and len(created) <= 100,
            'Summary child creation identity is empty or invalid')
    required = {'format', 'text', 'parent', 'edit', 'parentCreated'}
    allowed = required | {'unavailable', 'editCreated'}
    require(isinstance(draft, dict) and required <= draft.keys() <= allowed,
            'Summary draft fields are incomplete or unknown')
    require(draft['format'] == 'bandu-summary-reply-v1' and
            isinstance(expected_text, str) and len(expected_text) <= 64000 and
            isinstance(draft['text'], str) and draft['text'] == expected_text,
            'Summary draft format or personal text changed')
    require(type(draft['parent']) is int and draft['parent'] == child['id'] and
            draft['edit'] is None,
            'Summary draft is not on the actual completed child')
    require(isinstance(draft['parentCreated'], str) and
            draft['parentCreated'] == created,
            'Summary draft creation stamp does not bind the selected child')
    require('unavailable' not in draft or draft['unavailable'] is False,
            'Summary draft is unavailable or has an invalid availability marker')
    require(draft.get('editCreated') is None,
            'Summary draft retains an edit creation stamp without an edit')


def audit(root, output):
    from PIL import Image
    from pypdf import PdfReader

    root = Path(root).resolve()
    output = Path(output)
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
            assert tuple(db.execute('PRAGMA user_version').fetchone()) == (32,)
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
            assert parent['book_id'] == child['book_id'] == r['bookId']
            assert parent['idea_id'] is None and child['idea_id'] is None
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
            validate_summary_reply_draft(draft, expected_text=r['draftText'],
                                         child=child, book_id=r['bookId'])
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
        assert meta['schema'] == 32 and meta['secrets'] is False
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
    assert not output.exists()
    output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
    print(json.dumps(result, ensure_ascii=False))

    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    audit(args.root, args.output)


if __name__ == '__main__':
    main()
