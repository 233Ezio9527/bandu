"""Independently audit the owned offline 0.31 idea-management native library."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('ideas-v031-')
evidence=json.loads((root/'evidence.json').read_text(encoding='utf-8'))
assert evidence['verified'] and evidence['schema']==19 and evidence['realApiCalls']==0
assert evidence['archivedActionsDisabled']
assert not evidence['physicalTouchTested'] and not (root/'error.txt').exists()
original=root/'originals/book.txt'
with original.open('rb') as source:
    assert hashlib.file_digest(source,'sha256').hexdigest()==evidence['sourceSha256']
with sqlite3.connect((root/'reader.sqlite').as_uri()+'?mode=ro',uri=True) as db:
    assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    assert db.execute('PRAGMA user_version').fetchone()==(19,)
    assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(evidence['book'],)))==original.read_text(encoding='utf-8')
    assert db.execute('SELECT title,body,favorite,deleted FROM ideas WHERE id=?',(evidence['idea'],)).fetchone()==(evidence['currentTitle'],evidence['currentBody'],1,0)
    assert db.execute('SELECT title,body FROM idea_revisions WHERE idea_id=?',(evidence['idea'],)).fetchall()==[(evidence['originalTitle'],evidence['originalBody'])]
    assert db.execute('SELECT snapshot,content,status FROM idea_runs WHERE id=?',(evidence['run'],)).fetchone()==(evidence['originalRunSnapshot'],'这只是本地测试的旧讨论，保留最初的猜想。','complete')
    assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone()==(0,)
for name in ('edited-overview','old-discussion-retained','recoverable-deletion'):
    file=root/f'{name}.png'
    assert file.stat().st_size>1000 and file.read_bytes()[:8]==b'\x89PNG\r\n\x1a\n'
result={'verified':True,'originalAndCanonicalPreserved':True,'editedNoteAndRevisionVerified':True,
        'oldDiscussionSnapshotPreserved':True,'favoriteAndDeletionRestoreVerified':True,
        'realApiCalls':0,'nativeScreenshots':3,'physicalTouchTested':False}
output=root/'audit.json'
assert not output.exists()
output.write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(result))
