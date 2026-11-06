"""Independently decrypt owned synthetic native backup evidence with Python AESGCM."""
import argparse,hashlib,json,sqlite3,struct,tempfile
from pathlib import Path,PureWindowsPath
from contextlib import closing
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from PIL import Image
from backup_credential_audit import audit_capsule
from credential_reference_audit import audit_cipher,profile_slot,audit_portable_profiles
p=argparse.ArgumentParser();p.add_argument('root',type=Path);p.add_argument('--output',type=Path,required=True);args=p.parse_args();root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('credentials-v058-') and root.parent.name=='integration'
r=json.loads((root/'report.json').read_text(encoding='utf-8'));assert r['verified'] and r['syntheticOnly'] and r['realApiRequests']==0 and r['wrongPasswordKeptActiveLibrary']
assert r['schema']==32
assert r['sourceUnits']==20000000 and r['sourceBytes']==56800000
assert r['sourceSha256']=='68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
def owned(stored):
    parts=PureWindowsPath(stored).parts;at=parts.index(root.name);suffix=parts[at+1:];assert all(x not in ('.','..') and ':' not in x for x in suffix)
    result=root.joinpath(*suffix).resolve();assert result.is_relative_to(root);return result
def sha(path):
    with path.open('rb') as stream:return hashlib.file_digest(stream,'sha256').hexdigest()
assert sha(owned(r['source']))==r['sourceSha256'] and sha(owned(r['encrypted']))==r['encryptedSha256']
def check(file,portable=False):
    with closing(sqlite3.connect(file.as_uri()+'?mode=ro',uri=True)) as db:
        db.execute('PRAGMA cache_size=-8192');assert db.execute('PRAGMA user_version').fetchone()==(32,)
        assert db.execute('PRAGMA quick_check').fetchone()==('ok',) and db.execute('PRAGMA foreign_key_check').fetchall()==[]
        assert db.execute('SELECT count(*) FROM books').fetchone()==(1,) and db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT source_offset,font_size FROM reading_state').fetchone()==(26902,22)
        quote=db.execute('SELECT start,end,body FROM quotes').fetchone();assert quote[0:2]==(0,20) and len(quote[2].encode('utf-16-le'))//2==20
        assert db.execute('SELECT body FROM ideas').fetchone()==('合成银狐点子，完整备份必须保留。',)
        assert db.execute('SELECT content FROM idea_runs').fetchone()==('AI 原稿必须保留。',)
        assert db.execute('SELECT id,content FROM ai_explanations').fetchall()==[(r['historicalExplanationId'],'合成历史解释保留。')]
        assert db.execute('SELECT count(*) FROM api_profiles').fetchone()==(1,)
        assert db.execute('SELECT body FROM idea_summary_edits').fetchone()==('人工整理版本必须保留。',)
        assert db.execute('SELECT body FROM idea_drafts WHERE name=?',(f"summary-edit:{r['runId']}",)).fetchone()==('尚未完成的整理草稿。',)
        digest=hashlib.sha256();offset=0;ordinal=0
        for n,start,body in db.execute('SELECT ordinal,start,body FROM blocks ORDER BY ordinal'):
            assert n==ordinal and start==offset;digest.update(body.encode('utf-8'));offset+=len(body.encode('utf-16-le'))//2;ordinal+=1
        assert offset==20000000 and digest.hexdigest()==r['sourceSha256']
        assert db.execute('SELECT bytes,sha256 FROM original_fingerprints').fetchone()==(56800000,r['sourceSha256'])
        if portable:
            assert db.execute('SELECT path FROM books').fetchone()==(f"originals/{r['bookId']}.txt",)
            profile_slot(db,r['profileId'],portable=True)
            assert audit_portable_profiles(db)=={'api_profiles':1,'ai_explanations':1,'analysis_outputs':0,'report_versions':0}
check(root/'reader.sqlite');check(owned(r['restored'])/'reader.sqlite')
assert r['credentialsIncluded'] and r['credentialsCount']==1 and r['windowsSecureVaultRoundTrip'] and r['sourceVaultPreserved'] and r['previewDidNotWriteSecrets']
source_credential=audit_cipher(root,r['profileId'],r['sourceCipherSha256'],r['publicSyntheticCredential'],require_fresh=True)
restored_credential=audit_cipher(owned(r['restored']),r['profileId'],r['restoredCipherSha256'],r['publicSyntheticCredential'],require_fresh=True)
assert restored_credential['credentialSlot']==r['restoredCredentialRef']
assert source_credential['credentialSlot']==r['sourceCredentialRef']
assert restored_credential['credentialSlot']!=source_credential['credentialSlot']
assert not (owned(r['restored'])/'credentials.bin').exists()
with tempfile.TemporaryDirectory(prefix='encrypted-native-audit-',dir=root) as tmp:
    tmp=Path(tmp);plain=tmp/'plain.bandu'
    with owned(r['encrypted']).open('rb') as source,plain.open('xb') as dest:
        magic=source.read(8);assert magic==b'BANDUE1\n';size_bytes=source.read(4);size,=struct.unpack('<I',size_bytes);assert 2<=size<=4096
        raw=source.read(size);header=magic+size_bytes+raw;m=json.loads(raw)
        assert m['cipher']=='AES-256-GCM' and m['kdf']=='PBKDF2-HMAC-SHA256' and m['iterations']==600000 and m['chunkBytes']==65536
        import base64
        salt=base64.b64decode(m['salt'],validate=True);prefix=base64.b64decode(m['noncePrefix'],validate=True);assert len(salt)==16 and len(prefix)==8
        cipher=AESGCM(hashlib.pbkdf2_hmac('sha256',r['publicSyntheticPassword'].encode('utf-8'),salt,600000,32))
        remaining=m['plainBytes'];index=0
        while True:
            length_bytes=source.read(4);length,=struct.unpack('<I',length_bytes);assert length==min(remaining,65536)
            sealed=source.read(length+16);assert len(sealed)==length+16
            n=struct.pack('<I',index);chunk=cipher.decrypt(prefix+n,sealed,header+n+length_bytes);assert len(chunk)==length;dest.write(chunk)
            if length==0:break
            remaining-=length;index+=1
        assert source.read()==b'' and remaining==0
    assert plain.stat().st_size==m['plainBytes'] and owned(r['encrypted']).stat().st_size==len(header)+m['plainBytes']+(index+1)*20
    def entry(stream):
        size,=struct.unpack('<I',stream.read(4));assert 2<=size<=8192;return json.loads(stream.read(size))
    with plain.open('rb') as stream:
        assert stream.read(8)==b'BANDU01\n';meta=entry(stream);assert meta['schema']==32 and meta['version']==2 and meta['secrets'] is True and meta['secretProfiles']==1;names=set()
        while True:
            h=entry(stream)
            if 'end' in h:assert h['end']==len(names);break
            name=h['name'];assert name in {'reader.sqlite','credentials.bin',f"originals/{r['bookId']}.txt"} and name not in names
            target=tmp/('backup.sqlite' if name=='reader.sqlite' else 'credentials.bin' if name=='credentials.bin' else 'source.txt');digest=hashlib.sha256();remaining=h['length']
            with target.open('xb') as output:
                while remaining:
                    chunk=stream.read(min(65536,remaining));assert chunk;output.write(chunk);digest.update(chunk);remaining-=len(chunk)
            assert digest.hexdigest()==h['sha256']
            if name=='reader.sqlite':check(target,portable=True)
            elif name!='credentials.bin':assert target.stat().st_size==56800000 and digest.hexdigest()==r['sourceSha256']
            names.add(name)
        assert stream.read()==b'' and len(names)==3
    capsule=audit_capsule(tmp/'credentials.bin',r['publicSyntheticPassword'],tmp/'backup.sqlite',r['profileId'],r['publicSyntheticCredential'])
images={}
for name in ['password-setup.png','restore-preview.png','restore-ready.png']:
    file=root/name
    with Image.open(file) as im:im.load();assert im.width>=1000 and im.height>=600
    images[name]=sha(file)
audit={'verified':True,'independentPythonDecryption':True,'sourceUnits':20000000,'sourceBytes':56800000,'encryptedBytes':r['encryptedBytes'],'plainBackupBytes':m['plainBytes'],'dataFrames':index,'mandatoryTerminalTagVerified':True,'originalAndRestoredCanonicalSourceVerified':True,'quotesProgressSummaryDraftsPreserved':True,'credentialsExcluded':False,'credentialCapsule':capsule,'sourceCredentialAssociation':source_credential,'restoredCredentialAssociation':restored_credential,'portableCredentialReferencesExcluded':True,'windowsSecureVaultRoundTrip':True,'previewDidNotWriteSecrets':True,'realApiRequests':0,'exportMilliseconds':r['exportMilliseconds'],'restoreMilliseconds':r['restoreMilliseconds'],'profilePeakRssMiB':r['profilePeakRssMiB'],'profileIsNotReleasePrivateCommit':True,'images':images,'visualReviewRequired':True}
assert not args.output.exists();args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8');print(json.dumps(audit,ensure_ascii=False))
