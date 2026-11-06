"""Audit only an owned synthetic fallback fixture; never follow stored R: paths."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import struct
import tempfile

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('fallback-v037-')
result=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['version']=='0.37.0' and result['schema']==21 and result['syntheticOnly']
assert result['realApiRequests']==0 and result['loopbackRequests']==6
assert all(result[k] for k in ('fallbackInitiallyDisabled','mouseSelectionVerified','oldVersionPreserved','protocolValidated'))
wire=json.loads((root/'wire.json').read_text(encoding='utf-8'))
assert [r['profile'] for r in wire]==['p','p','b','p','p','b']
assert all(r['authorizationMatched'] and r['includeUsage'] and r['maxTokens']==256 and
           r['sourceSha256Utf8']==result['originalSha256'] and
           r['model']==('primary' if r['profile']=='p' else 'backup') for r in wire)

def check(path):
    db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(21,)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        assert db.execute('SELECT COUNT(*) FROM books').fetchone()==(1,)
        book=result['book']
        text=''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)))
        assert len(text.encode('utf-16-le'))//2==result['units']
        assert hashlib.sha256(text.encode('utf-8')).hexdigest()==result['originalSha256']
        assert db.execute('SELECT start,end FROM read_ranges WHERE book_id=?',(book,)).fetchall()==[(0,result['units'])]
        settings=json.loads(db.execute('SELECT config FROM companion_settings WHERE book_id=?',(book,)).fetchone()[0])
        assert settings['profileId']=='p' and settings['fallbackProfileId']=='b' and settings['strict'] is True
        versions=db.execute('SELECT id,parent_id,start,end,source,profile,content,status,usage,attempts FROM ai_explanations ORDER BY id').fetchall()
        assert len(versions)==2 and [v[0] for v in reversed(versions)]==result['versions']
        assert versions[0][1] is None and versions[1][1]==versions[0][0]
        for index,v in enumerate(versions,1):
            assert v[2:5]==(0,result['units'],text)
            profile=json.loads(v[5])
            assert profile['id']=='b' and profile['model']=='backup' and profile['maxTokens']==256
            assert profile['pricing']['currency']=='USD'
            assert f'备用回答 {index}' in v[6] and v[7:] == ('complete',12,3)
        rows=db.execute('SELECT profile_id,model,attempt,state,output_limit,reported_input,reported_output,reported_cached_input,reported_total,pricing_json,call_id FROM ai_usage_attempts ORDER BY id').fetchall()
        assert len(rows)==6 and [r[0] for r in rows]==['p','p','b','p','p','b']
        assert [r[2] for r in rows]==[1,2,3,1,2,3]
        assert rows[0][10]==rows[1][10]==rows[2][10] and rows[3][10]==rows[4][10]==rows[5][10] and rows[0][10]!=rows[3][10]
        numerator=0
        for r in rows:
            assert r[4]==256
            price=json.loads(r[9])
            if r[0]=='p':
                assert r[1]=='primary' and r[3]=='retried' and r[5:9]==(None,None,None,None)
                assert price['currency']=='CNY'
            else:
                assert r[1]=='backup' and r[3]=='complete' and r[5:9]==(10,2,4,12)
                assert price['currency']=='USD' and price['model']=='backup'
                # Input counts already include cache hits; the configured rate
                # applies to that complete provider-reported input count.
                numerator+=10*price['inputMicroPerMillion']+2*price['outputMicroPerMillion']
        assert numerator==28*1000000
        assert db.execute('SELECT COUNT(*) FROM analysis_outputs').fetchone()==(0,)
        return text
    finally: db.close()

text=check(root/'reader.sqlite')
managed=Path(result['managedSource'])
assert managed.parent.name=='originals' and managed.parent.parent.name==root.name
assert (root/'originals'/managed.name).read_text(encoding='utf-8')==text
restored=Path(result['restoredDirectory'])
assert restored.parent.name=='restored-libraries' and restored.parent.parent.name==root.name
assert re.fullmatch(r'restore-[0-9]+',restored.name)
restored=root/'restored-libraries'/restored.name
assert (restored/'validated.json').is_file() and not (restored/'secrets').exists()
check(restored/'reader.sqlite')
assert (restored/'originals'/f'{result["book"]}.txt').read_text(encoding='utf-8')==text

def header(stream):
    raw=stream.read(4);assert len(raw)==4
    size,=struct.unpack('<I',raw);assert 2<=size<=8192
    value=stream.read(size);assert len(value)==size
    return json.loads(value.decode('utf-8'))
backup=Path(result['backup'])
assert backup.parent.name=='backup' and backup.parent.parent.name==root.name
with (root/'backup'/backup.name).open('rb') as stream,tempfile.TemporaryDirectory(prefix='bandu-fallback-audit-',dir=root) as work:
    assert stream.read(8)==b'BANDU01\n'
    meta=header(stream)
    assert meta['schema']==21 and meta['format']=='bandu-library' and meta['secrets'] is False and meta['books']==1
    names=[]
    while True:
        entry=header(stream)
        if 'end' in entry:
            assert entry['end']==len(names)==2 and not stream.read(1)
            break
        name=entry['name'];assert name in ('reader.sqlite',f'originals/{result["book"]}.txt') and name not in names
        assert 0<entry['length']<4*1024*1024
        data=stream.read(entry['length'])
        assert len(data)==entry['length'] and hashlib.sha256(data).hexdigest()==entry['sha256']
        assert b'synthetic-primary' not in data and b'synthetic-backup' not in data
        names.append(name)
        if name=='reader.sqlite':
            path=Path(work)/name;path.write_bytes(data);check(path)
        else: assert entry['sha256']==result['originalSha256']
images={}
for name in ('configured-reader','backup-answer','regenerated-answer','actual-usage'):
    data=(root/f'{name}.png').read_bytes();assert data.startswith(b'\x89PNG\r\n\x1a\n') and len(data)>1000
    images[name+'.png']=hashlib.sha256(data).hexdigest()
audit={'verified':True,'root':str(root),'schema':21,'loopbackRequests':6,'realApiRequests':0,
       'retainedVersions':2,'actualModel':'backup','reportedTokens':24,'estimatedUsd':'0.000028',
       'unknownPrimaryAttempts':4,'originalPreserved':True,'backupAndInspectedRestoreVerified':True,
       'credentialsExcluded':True,'images':images,'visualReviewRequired':True}
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
