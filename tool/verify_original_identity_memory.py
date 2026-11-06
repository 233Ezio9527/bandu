"""Independently inspect the added large-file duplicate workload."""
import hashlib
import json
from pathlib import Path
import sqlite3


def audit_original_identity(root,report):
    assert root.name.startswith(('bandu-full-v041-','bandu-full-v043-','bandu-full-v044-')) and report['input']['originalIdentity'] is True
    probe=json.loads((root/'original-identity-probe.json').read_text(encoding='utf-8'))
    before=json.loads((root/'original-before.json').read_text(encoding='utf-8'))
    candidate=report['input'].get('originalIdentityCandidates',False)
    expected=1 if candidate else 1000
    assert probe.get('candidateMode',False)==candidate
    if candidate:assert probe['legacyHashedBooks']==1
    assert probe['verified'] and probe['synthetic'] and probe['realApiRequests']==0
    assert probe['cycles']==4 and probe['bookIds']==[1,1,1,1]
    assert probe['legacyRowsVisited']==[1000,0,0,0]
    assert probe['fingerprints']==expected
    assert probe['bookCount']==probe['managedFiles']==1000
    assert probe['sourceBytes']==before['bytes'] and probe['sourceSha256']==before['sha256']
    assert probe['parserCallbacks']==0 and probe['hashReadChunkBytes']==65536
    for key in ('mainReadingAndRangesPreserved','mainOptionsAndLedgerPreserved','legacyFilenameNotInvented'):
        assert probe[key]
    db=sqlite3.connect((root/'reader.sqlite').as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(26 if root.name.startswith('bandu-full-v044-') else 25,)
        assert db.execute('SELECT count(*) FROM original_fingerprints').fetchone()==(expected,)
        count=0
        for book,name,format,length,digest,path in db.execute('''SELECT f.book_id,f.name,f.format,f.bytes,f.sha256,b.path
            FROM original_fingerprints f JOIN books b ON b.id=f.book_id ORDER BY f.book_id'''):
            source=Path(path).resolve()
            assert source.is_relative_to(root/'originals') and source.is_file()
            assert name=='' and format=='txt' and source.stat().st_size==length
            actual=hashlib.sha256()
            with source.open('rb') as stream:
                while chunk:=stream.read(65536):actual.update(chunk)
            assert actual.hexdigest()==digest
            stored_text=hashlib.sha256()
            for body, in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)):
                stored_text.update(body.encode('utf-16-le'))
            source_text=hashlib.sha256()
            with source.open('r',encoding='utf-8-sig',newline='') as stream:
                while chunk:=stream.read(32768):source_text.update(chunk.encode('utf-16-le'))
            assert stored_text.digest()==source_text.digest(),book
            if book==1:assert digest==before['sha256'] and length==before['bytes']
            count+=1
        assert count==expected
    finally:
        db.close()
    for cycle in range(4):
        for state in ('before','after'):
            assert sum(p['name']==f'original-duplicate-{state}-{cycle}' for p in report['phases'])==1
    assert len([p for p in (root/'originals').iterdir() if p.is_file()])==1000
    return {'verified':True,'cycles':4,'legacyFingerprints':expected,'candidateMode':candidate,'managedFilesAfter':1000,
            'sourceBytes':before['bytes'],'sourceSha256':before['sha256'],'readChunkBytes':65536,
            'parserCallbacks':0,'realApiRequests':0,'temporaryCopiesReleased':True,'legacyCanonicalSourcesVerified':expected}
