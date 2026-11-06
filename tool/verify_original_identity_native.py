"""Independent audit of a synthetic duplicate-file and recycle-restore run."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import struct
import tempfile

from PIL import Image

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('original-v041-')
assert root.parent.name=='integration' and root.parent.parent.name=='artifacts'
assert not (root/'error.txt').exists()
result=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['version']=='0.41.0' and result['schema']==25 and result['syntheticOnly']
assert result['realApiRequests']==0 and result['retainedFontSize']==22
for flag in ('legacyFilenameUnknown','reusedExistingBook','explicitRecycleRestore','noNewAnalysisPrompt'):
    assert result[flag]
assert result['requestedSourceVisible'] is True
book=result['bookId'];selected=result['selectedSource'];offset=result['requestedOffset']
assert selected==[book,0,2,'银狐'] and offset>10000
managed=Path(result['managedSource'])
assert managed.parent.name=='originals' and managed.parent.parent.name==root.name
assert re.fullmatch(r'[0-9]+-[0-9a-f]{1,8}\.txt',managed.name)
source=(root/'originals'/managed.name).resolve()
assert source.is_relative_to(root)
raw=source.read_bytes()
assert len(raw)==result['sourceBytes'] and hashlib.sha256(raw).hexdigest()==result['sourceSha256']
canonical=raw.decode('utf-8')
assert len(canonical.encode('utf-16-le'))//2==result['sourceUnits']
assert hashlib.sha256(canonical.encode('utf-8')).hexdigest()==result['canonicalSha256Utf8']
assert canonical.index('第 1000 段')==offset
visible=result['visibleSourceRanges']
assert visible and all(0<a<b<=len(canonical) for a,b in visible)
assert any(a<=offset<b for a,b in visible)
assert len([p for p in (root/'originals').iterdir() if p.is_file()])==1


def check(path,portable=False):
    db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(25,)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        assert db.execute('SELECT count(*) FROM books').fetchone()==(1,)
        record=db.execute('SELECT id,title,path,units,state,kind FROM books').fetchone()
        assert record[0]==book and record[1]=='改过书名的原书'
        assert record[3:]==(result['sourceUnits'],'ready','text')
        if portable:
            assert record[2]==f'originals/{book}.txt'
        body=''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)))
        assert body==canonical
        assert db.execute('SELECT book_id,name,format,bytes,sha256 FROM original_fingerprints').fetchall()==[(book,'','txt',len(raw),result['sourceSha256'])]
        assert any(row[1]=='original_fingerprint_lookup' for row in db.execute('PRAGMA index_list(original_fingerprints)'))
        assert db.execute('SELECT book_id,start,end,body FROM quotes').fetchall()==[tuple(selected)]
        position,font=db.execute('SELECT source_offset,font_size FROM reading_state WHERE book_id=?',(book,)).fetchone()
        assert abs(position-offset)<=120 and font==22
        ranges=db.execute('SELECT start,end FROM read_ranges WHERE book_id=? ORDER BY start',(book,)).fetchall()
        assert ranges and all(any(a<=start<end<=b for a,b in visible) for start,end in ranges)
        assert db.execute('SELECT trashed FROM book_library WHERE book_id=?',(book,)).fetchone()==(0,)
        for table in ('api_profiles','ai_usage_attempts','ai_explanations'):
            assert db.execute(f'SELECT count(*) FROM {table}').fetchone()==(0,)
        settings=db.execute('SELECT config FROM companion_settings WHERE book_id=?',(book,)).fetchone()
        assert settings is None or json.loads(settings[0]).get('strict',True) is True
    finally:
        db.close()


check(root/'reader.sqlite')
restored=Path(result['restoredDirectory'])
assert restored.parent.name=='restored-libraries' and restored.parent.parent.name==root.name
restored=root/'restored-libraries'/restored.name
assert (restored/'validated.json').is_file() and not (restored/'secrets').exists()
check(restored/'reader.sqlite')
assert (restored/f'originals/{book}.txt').read_bytes()==raw
snapshot=Path(result['legacySnapshot'])
assert snapshot.parent.name=='migration-backups' and snapshot.parent.parent.name==root.name
db=sqlite3.connect((root/'migration-backups'/snapshot.name).as_uri()+'?mode=ro',uri=True)
try:
    assert db.execute('PRAGMA user_version').fetchone()==(24,)
    assert not db.execute("SELECT name FROM sqlite_master WHERE name='original_fingerprints'").fetchall()
    assert db.execute('SELECT source_offset,font_size FROM reading_state WHERE book_id=?',(book,)).fetchone()==(offset,22)
    assert db.execute('SELECT book_id,start,end,body FROM quotes').fetchall()==[tuple(selected)]
    assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)))==canonical
finally:
    db.close()


def header(stream):
    size,=struct.unpack('<I',stream.read(4))
    assert 2<=size<=8192
    return json.loads(stream.read(size).decode('utf-8'))


backup=Path(result['backup'])
assert backup.parent.name=='backup' and backup.parent.parent.name==root.name
with (root/'backup'/backup.name).open('rb') as stream,tempfile.TemporaryDirectory(prefix='original-audit-',dir=root) as tmp:
    assert stream.read(8)==b'BANDU01\n'
    meta=header(stream)
    assert meta['schema']==25 and meta['books']==1 and meta['secrets'] is False
    names=set()
    while True:
        entry=header(stream)
        if 'end' in entry:
            assert entry['end']==len(names)==2 and not stream.read(1)
            break
        name=entry['name']
        assert name not in names and name in {'reader.sqlite',f'originals/{book}.txt'}
        assert 0<entry['length']<32*1024*1024
        data=stream.read(entry['length'])
        assert len(data)==entry['length'] and hashlib.sha256(data).hexdigest()==entry['sha256']
        names.add(name)
        if name=='reader.sqlite':
            path=Path(tmp)/name;path.write_bytes(data);check(path,portable=True)
        else:
            assert data==raw
images={}
for name in ('reused-reader','recycle-choices','restored-reader'):
    path=root/f'{name}.png';picture=Image.open(path);picture.load()
    assert picture.width>=1000 and picture.height>=600
    images[path.name]=hashlib.sha256(path.read_bytes()).hexdigest()
audit={'verified':True,'root':str(root),'schema':25,'legacySchema':24,'bookId':book,
       'originalBytes':len(raw),'originalSha256':result['sourceSha256'],
       'oneManagedOriginalRetained':True,'canonicalQuotesAndProgressPreserved':True,
       'unknownLegacyFilenameNotInvented':True,'jumpDidNotGrantSkippedText':True,
       'backupAndInspectedRestoreVerified':True,'credentialsExcluded':True,'realApiRequests':0,
       'images':images,'visualReviewRequired':True}
assert not args.output.exists()
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
