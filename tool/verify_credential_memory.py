"""Audit the separate complete-app, one-book encrypted-backup Release workload."""
import argparse,base64,hashlib,json,sqlite3,statistics,struct,tempfile
from pathlib import Path
from contextlib import closing
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from backup_credential_audit import audit_capsule
p=argparse.ArgumentParser();p.add_argument('root',type=Path);p.add_argument('--output',type=Path,required=True);a=p.parse_args();root=a.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('bandu-full-v046-credentials')
r=json.loads((root/'report.json').read_text(encoding='utf-8'));probe=json.loads((root/'encrypted-backup-probe.json').read_text(encoding='utf-8'));process=json.loads((root/'process-summary.json').read_text(encoding='utf-8-sig'));before=json.loads((root/'original-before.json').read_text(encoding='utf-8'))
assert r['verified'] and r['encryptedBackupVerified'] and not r['historyMarkdownVerified'] and r['libraryClosedBeforeReport'] and r['attemptedRequests']==0 and not r['screenshotsCaptured']
assert r['input']['encryptedOnly'] is True and r['input']['books']==1 and r['input']['cycles']==2
assert probe['credentialsIncluded'] and probe['previewDidNotWriteSecrets']
assert probe['verified'] and probe['synthetic'] and probe['cycles']==2 and probe['realApiRequests']==0 and probe['cancelKeptOriginalLibrary']
assert process['observedChildren']==0 and not (root/'error.txt').exists()
assert probe['sourceSha256']==before['sha256']=='68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb' and probe['sourceBytes']==before['bytes']==56800000
with (root/'originals/probe.txt').open('rb') as stream:assert hashlib.file_digest(stream,'sha256').hexdigest()==before['sha256']
def check(file,portable=False):
    with closing(sqlite3.connect(file.as_uri()+'?mode=ro',uri=True)) as db:
        db.execute('PRAGMA cache_size=-8192');assert db.execute('PRAGMA user_version').fetchone()==(26,) and db.execute('PRAGMA quick_check').fetchone()==('ok',) and db.execute('PRAGMA foreign_key_check').fetchall()==[]
        assert db.execute('SELECT count(*) FROM books').fetchone()==(1,) and db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()==(0,)
        offset=0;ordinal=0;digest=hashlib.sha256()
        for n,start,body in db.execute('SELECT ordinal,start,body FROM blocks ORDER BY ordinal'):
            assert n==ordinal and start==offset;offset+=len(body.encode('utf-16-le'))//2;ordinal+=1;digest.update(body.encode('utf-8'))
        assert offset==20000000 and digest.hexdigest()==before['sha256']
        if portable:assert db.execute('SELECT path FROM books').fetchone()==('originals/1.txt',)
check(root/'reader.sqlite')
phases=r['phases'];names=[s['name'] for s in phases];assert len(names)==len(set(names)) and names[-1]=='encrypted-shelf-idle'
assert phases[-1]['readerSurfaces']==0
for cycle in range(2):
    for name in ['maintenance-open','password-ready','export-active','export-complete','unlock-active','restore-preview','restore-cancelled','maintenance-closed']:
        assert names.count(f'encrypted-{name}-{cycle}')==1
assert len(probe['exports'])==2
results=[]
for stored in probe['exports']:
    file=Path(stored).resolve();assert file.is_relative_to(root/'exports') and file.is_file()
    with tempfile.TemporaryDirectory(dir=root,prefix='encrypted-memory-audit-') as work:
        work=Path(work);plain=work/'plain.bandu'
        with file.open('rb') as source,plain.open('xb') as out:
            magic=source.read(8);assert magic==b'BANDUE1\n';length_bytes=source.read(4);length,=struct.unpack('<I',length_bytes);assert 2<=length<=4096
            raw=source.read(length);header=magic+length_bytes+raw;m=json.loads(raw)
            assert m['v']==1 and m['cipher']=='AES-256-GCM' and m['kdf']=='PBKDF2-HMAC-SHA256' and m['iterations']==600000 and m['chunkBytes']==65536
            salt=base64.b64decode(m['salt'],validate=True);prefix=base64.b64decode(m['noncePrefix'],validate=True);assert len(salt)==16 and len(prefix)==8
            cipher=AESGCM(hashlib.pbkdf2_hmac('sha256',probe['publicSyntheticPassword'].encode(),salt,600000,32));remaining=m['plainBytes'];index=0
            while True:
                count_bytes=source.read(4);count,=struct.unpack('<I',count_bytes);assert count==min(remaining,65536)
                sealed=source.read(count+16);assert len(sealed)==count+16;n=struct.pack('<I',index)
                body=cipher.decrypt(prefix+n,sealed,header+n+count_bytes);out.write(body)
                if count==0:break
                remaining-=count;index+=1
            assert remaining==0 and source.read()==b''
        assert file.stat().st_size==len(header)+m['plainBytes']+(index+1)*20
        def entry(stream):
            n,=struct.unpack('<I',stream.read(4));assert 2<=n<=8192;return json.loads(stream.read(n))
        with plain.open('rb') as source:
            assert source.read(8)==b'BANDU01\n';meta=entry(source);assert meta['schema']==26 and meta['version']==2 and meta['secrets'] is True and meta['secretProfiles']==1;seen=set()
            while True:
                h=entry(source)
                if 'end' in h:assert h['end']==len(seen);break
                name=h['name'];assert name in {'reader.sqlite','originals/1.txt','credentials.bin'} and name not in seen
                target=work/('snapshot.sqlite' if name=='reader.sqlite' else 'credentials.bin' if name=='credentials.bin' else 'source.txt');remaining=h['length'];digest=hashlib.sha256()
                with target.open('xb') as out:
                    while remaining:
                        chunk=source.read(min(65536,remaining));assert chunk;out.write(chunk);digest.update(chunk);remaining-=len(chunk)
                assert digest.hexdigest()==h['sha256']
                if name=='reader.sqlite':check(target,portable=True)
                elif name!='credentials.bin':assert target.stat().st_size==56800000 and digest.hexdigest()==before['sha256']
                seen.add(name)
            assert source.read()==b'' and len(seen)==3
        capsule=audit_capsule(work/'credentials.bin',probe['publicSyntheticPassword'],work/'snapshot.sqlite',probe['profileId'],probe['publicSyntheticCredential'])
        results.append({'bytes':file.stat().st_size,'plaintextBytes':m['plainBytes'],'dataFrames':index,'terminalTagVerified':True,'credentialCapsule':capsule})
result={'verified':True,'completeAppRelease':True,'workload':'one 20-million-UTF16-unit book, two key-inclusive encrypted export and cancelled-restore cycles; distinct from 0.44 1000-book 194-stage workload','phases':len(phases),'sourceUnits':20000000,'sourceBytes':56800000,'cycles':2,'independentPythonDecryptionAndCanonicalAudit':True,'exports':results,'exportMilliseconds':probe['exportMilliseconds'],'restoreMilliseconds':probe['restoreMilliseconds'],'osPeakWorkingSetMiB':process['osPeakWorkingSetMiB'],'osPeakPrivateCommitMiB':process['osPeakPrivateCommitMiB'],'private250MiBTargetMet':process['osPeakPrivateCommitMiB']<=250,'observedChildren':0,'realApiRequests':0,'limits':'Hidden warm-up frames, callback actions, no forced GC. Not GPU FPS, Android PSS, physical gestures, long-duration or identical-workload comparison.'}
assert not a.output.exists();a.output.write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8');print(json.dumps(result,ensure_ascii=False))
