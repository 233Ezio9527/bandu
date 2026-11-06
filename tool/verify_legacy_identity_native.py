"""Independently audit candidate and full legacy identity states in an owned fixture."""
import argparse
import hashlib
import json
from pathlib import Path, PureWindowsPath
import sqlite3

from PIL import Image

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('identity-v043-')
assert root.parent.name=='integration' and root.parent.parent.name=='artifacts'
assert not (root/'error.txt').exists()
r=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert r['verified'] and r['syntheticOnly'] and r['version']=='0.43.0' and r['schema']==25
assert r['bookCount']==r['managedFiles']==r['firstLegacyRowsVisited']==1001
assert r['firstLegacyHashedBooks']==r['firstFingerprints']==1
assert r['fullFingerprints']==1000 and r['knownDuplicateSkippedLegacy']
assert r['parserCallbacks']==r['realApiRequests']==0
assert r['sourceUnits']==20000000 and r['sourceBytes']==56800000
assert r['sourceSha256']=='68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
assert r['candidateSnapshot']=='candidate-index.sqlite' and r['retainedOffset']==26902
book=r['bookId'];selected=r['selectedSource']
assert selected[:3]==[book,0,20] and len(selected[3].encode('utf-16-le'))//2==20

def owned(path):
    parts=PureWindowsPath(path).parts;at=parts.index(root.name)
    assert all(p not in ('.','..') and ':' not in p for p in parts[at+1:])
    result=root.joinpath(*parts[at+1:]).resolve()
    assert result.is_relative_to(root/'originals') and result.is_file()
    return result

hashes={}
def digest(path):
    if path in hashes:return hashes[path]
    value=hashlib.sha256()
    with path.open('rb') as stream:
        while chunk:=stream.read(65536):value.update(chunk)
    hashes[path]=value.hexdigest();return hashes[path]

primary=owned(r['source'])
assert primary.stat().st_size==56800000 and digest(primary)==r['sourceSha256']
assert len([p for p in (root/'originals').iterdir() if p.is_file()])==1001
assert (root/'originals'/'unsupported.pdf').read_bytes()==b'%PDF synthetic unsupported legacy'

def check(path,expected):
    db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(25,)
        assert db.execute('PRAGMA quick_check').fetchone()==('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall()==[]
        assert db.execute('SELECT count(*) FROM books').fetchone()==(1001,)
        assert db.execute('SELECT count(*) FROM original_fingerprints').fetchone()==(expected,)
        assert db.execute('SELECT count(*) FROM read_ranges').fetchone()==(0,)
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT source_offset,font_size FROM reading_state WHERE book_id=?',(book,)).fetchone()==(26902,22)
        assert db.execute('SELECT start,end,body FROM quotes WHERE book_id=?',(book,)).fetchall()==[(0,20,selected[3])]
        for identity,name,format,length,sha,path in db.execute('SELECT f.book_id,f.name,f.format,f.bytes,f.sha256,b.path FROM original_fingerprints f JOIN books b ON b.id=f.book_id ORDER BY f.book_id'):
            source=owned(path)
            assert name=='' and format=='txt' and length==source.stat().st_size and sha==digest(source)
            if expected==1:assert identity==book
        kinds=db.execute('SELECT kind,count(*) FROM books GROUP BY kind').fetchall()
        assert dict(kinds)=={'pdf':1,'text':1000}
        for identity,units,path in db.execute("SELECT id,units,path FROM books WHERE kind='text' ORDER BY id"):
            value=hashlib.sha256();offset=0;ordinal=0
            for n,start,body in db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=? ORDER BY ordinal',(identity,)):
                assert n==ordinal and start==offset
                value.update(body.encode('utf-8'));offset+=len(body.encode('utf-16-le'))//2;ordinal+=1
            assert offset==units and value.hexdigest()==digest(owned(path))
    finally:db.close()

check(root/'candidate-index.sqlite',1)
check(root/'reader.sqlite',1000)
images={}
for name in ['manual-ready','manual-complete']:
    path=root/f'{name}.png'
    with Image.open(path) as image:
        image.load();assert image.width>=1000 and image.height>=600
    images[path.name]=hashlib.sha256(path.read_bytes()).hexdigest()
result={'verified':True,'root':str(root),'schema':25,'books':1001,'sourceUnits':20000000,
    'candidateSnapshotFingerprints':1,'fullSnapshotFingerprints':1000,'legacyHashedBooksDuringCandidateLookup':1,
    'knownDuplicateSkippedLegacy':True,'canonicalSourcesVerified':1000,'quotesProgressAndReadScopePreserved':True,
    'unsupportedPdfPreserved':True,'parserCallbacks':0,'realApiRequests':0,
    'profilePeakRssMiB':round(r['profilePeakRssBytes']/1048576,2),
    'profileRssIsNotFullReleasePrivateCommit':True,'images':images,'visualReviewRequired':True}
assert not args.output.exists()
args.output.write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(result,ensure_ascii=False))
