"""Independent audit of owned synthetic per-book storage and cache cleanup."""
import argparse
import hashlib
import json
from pathlib import Path, PureWindowsPath
import sqlite3
import struct
import tempfile

from PIL import Image

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('storage-v042-')
assert root.parent.name=='integration' and root.parent.parent.name=='artifacts'
assert not (root/'error.txt').exists()
result=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['verified'] and result['syntheticOnly'] and result['version']=='0.42.0' and result['schema']==25
assert result['realApiRequests']==0 and result['readingOffset']==4
assert result['fontAdmissionBefore']==result['fontAdmissionAfter']==0
for name in ['cancelPreservedCache','unrelatedCachePreserved','quotePreserved','fontRemovedWithoutLoading']:
    assert result[name]

def owned(stored):
    parts=PureWindowsPath(stored).parts
    at=parts.index(root.name)
    assert all(p not in ('..','.') and ':' not in p for p in parts[at+1:])
    path=root.joinpath(*parts[at+1:]).resolve()
    assert path.is_relative_to(root)
    return path

source=owned(result['source'])
assert source.parent==root/'originals'
raw=source.read_bytes()
assert len(raw)==result['sourceBytes']==result['exclusiveFileBytesBefore']==result['canonicalPayloadBytesBefore']
assert hashlib.sha256(raw).hexdigest()==result['sourceSha256']
assert raw.decode('utf-8')==result['canonicalText']
assert result['cacheBytesBefore']==8192 and result['cacheFilesAfter']==0
cache=root/'originals'/'.bandu-epub-cache'/source.name
assert cache.is_dir() and not any(p.is_file() for p in cache.rglob('*'))
assert (root/'originals'/'.bandu-epub-cache'/'unrelated.txt'/'keep.bin').read_bytes()==bytes([7,8,9])

book=result['bookId'];large=result['largeBookId']
assert large!=book and result['largeBookUnits']==20000000
assert result['largeSourceBytes']==result['largePayloadBytes']==56800000
assert result['largeSourceSha256']=='68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
assert 0<=result['largeUsageMilliseconds']<45000
assert 0<result['profileCurrentRssBytes']<=result['profilePeakRssBytes']

def stream_hash(path):
    digest=hashlib.sha256()
    with path.open('rb') as stream:
        while chunk:=stream.read(65536):digest.update(chunk)
    return digest.hexdigest()

def check(path,portable=False):
    db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(25,)
        assert db.execute('PRAGMA quick_check').fetchone()==('ok',)
        assert db.execute('PRAGMA foreign_key_check').fetchall()==[]
        assert db.execute('SELECT count(*) FROM books').fetchone()==(2,)
        assert db.execute('SELECT count(*) FROM local_fonts').fetchone()==(0,)
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT source_offset,font_size FROM reading_state WHERE book_id=?',(book,)).fetchone()==(4,22)
        assert db.execute('SELECT body FROM quotes WHERE book_id=?',(book,)).fetchall()==[('银狐',)]
        assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)))==raw.decode('utf-8')
        assert db.execute('SELECT bytes,sha256 FROM original_fingerprints WHERE book_id=?',(book,)).fetchone()==(len(raw),result['sourceSha256'])
        path,=db.execute('SELECT path FROM books WHERE id=?',(book,)).fetchone()
        if portable:assert path==f'originals/{book}.txt'
        else:assert owned(path).read_bytes()==raw
        large_path,units=db.execute('SELECT path,units FROM books WHERE id=?',(large,)).fetchone()
        assert units==20000000
        if portable:assert large_path==f'originals/{large}.txt'
        else:
            managed=owned(large_path)
            assert managed.stat().st_size==56800000 and stream_hash(managed)==result['largeSourceSha256']
        digest=hashlib.sha256();offset=0;ordinal=0
        for n,start,body in db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=? ORDER BY ordinal',(large,)):
            assert n==ordinal and start==offset
            digest.update(body.encode('utf-8'));offset+=len(body.encode('utf-16-le'))//2;ordinal+=1
        assert offset==20000000 and digest.hexdigest()==result['largeSourceSha256']
        assert db.execute('SELECT bytes,sha256 FROM original_fingerprints WHERE book_id=?',(large,)).fetchone()==(56800000,result['largeSourceSha256'])
        assert db.execute('SELECT count(*) FROM read_ranges WHERE book_id=?',(large,)).fetchone()==(0,)

    finally:db.close()

check(root/'reader.sqlite')
restored=owned(result['restored'])
assert restored.is_dir()
check(restored/'reader.sqlite')

def header(stream):
    length,=struct.unpack('<I',stream.read(4))
    assert 2<=length<=8192
    return json.loads(stream.read(length).decode('utf-8'))

backup=owned(result['backup'])
assert backup.parent==root/'backup-export'
with backup.open('rb') as stream,tempfile.TemporaryDirectory(prefix='storage-audit-',dir=root) as tmp:
    assert stream.read(8)==bytes([66,65,78,68,85,48,49,10])
    meta=header(stream)
    assert meta['schema']==25 and meta['books']==2 and meta['secrets'] is False
    names=set()
    while True:
        entry=header(stream)
        if 'end' in entry:
            assert entry['end']==len(names)==3 and not stream.read(1)
            break
        name=entry['name']
        assert name not in names and name in {'reader.sqlite',f'originals/{book}.txt',f'originals/{large}.txt'}
        assert 0<entry['length']<256*1024*1024
        digest=hashlib.sha256();remaining=entry['length']
        target=Path(tmp)/('reader.sqlite' if name=='reader.sqlite' else 'source.txt')
        with target.open('wb') as output:
            while remaining:
                chunk=stream.read(min(65536,remaining));assert chunk
                output.write(chunk);digest.update(chunk);remaining-=len(chunk)
        assert digest.hexdigest()==entry['sha256']
        if name=='reader.sqlite':check(target,portable=True)
        elif name==f'originals/{book}.txt':assert target.read_bytes()==raw
        else:assert entry['length']==56800000 and digest.hexdigest()==result['largeSourceSha256']
        names.add(name)
images={}
for name in ['book-storage','cleanup-preview','cleanup-complete','font-library']:
    path=root/f'{name}.png'
    with Image.open(path) as picture:
        picture.load();assert picture.width>=1000 and picture.height>=600
    images[path.name]=hashlib.sha256(path.read_bytes()).hexdigest()
audit={'verified':True,'root':str(root),'schema':25,'sourceBytes':len(raw),
       'sourceSha256':result['sourceSha256'],'cancelPreservedCache':True,
       'onlySelectedCacheRemoved':True,'canonicalQuotesProgressPreserved':True,
       'metadataOnlyFontManagement':True,'largeBookUnits':20000000,'largeSourceBytes':56800000,
       'largeUsageMilliseconds':result['largeUsageMilliseconds'],
       'profilePeakRssMiB':round(result['profilePeakRssBytes']/1048576,2),
       'profileRssIsNotReleaseOrPrivateCommitEvidence':True,'backupAndInspectedRestoreVerified':True,
       'credentialsExcluded':True,'realApiRequests':0,'images':images,'visualReviewRequired':True}
assert not args.output.exists()
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
