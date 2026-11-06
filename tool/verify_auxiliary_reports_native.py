"""Independent owned-fixture audit: auxiliary notes, image pages and reports."""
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
assert root.drive.upper()=='D:' and root.name.startswith('auxiliary-reports-v035-')
result=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['version']=='0.35.0' and result['schema']==21 and result['syntheticOnly']
assert result['realApiRequests']==0 and result['originalPreserved'] and not result['auxiliaryTextAppended']
focus='情节、人物与关系；世界观、设定与动物种族；重点看动物种族的生态关系'
assert result['reportFocus']==focus and result['reportStatus']=='paused'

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
        assert hashlib.sha256(text.encode('utf-8')).hexdigest()==result['canonicalSha256Utf8']
        assert '河岸种族的一员' not in text and '不相关的' not in text
        images=db.execute('SELECT start,end,image,document FROM epub_runs WHERE image IS NOT NULL ORDER BY id').fetchall()
        assert images==[(0,0,'OEBPS/Images/front.png','OEBPS/Text/第0.xhtml'),
                        (result['units'],result['units'],'OEBPS/Images/back.png','OEBPS/Text/第1.xhtml')]
        assert db.execute("SELECT COUNT(*) FROM epub_anchors a JOIN epub_documents d ON d.id=a.document_id WHERE d.path='OEBPS/Notes/notes.xhtml'").fetchone()==(0,)
        assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT COUNT(*) FROM ai_explanations').fetchone()==(0,)
        reports=db.execute('SELECT focus,status,prepared FROM reports').fetchall()
        assert reports==[(focus,'paused',1)]
        assert db.execute('SELECT COUNT(*) FROM report_versions').fetchone()==(0,)
        assert db.execute('SELECT COUNT(*) FROM report_nodes').fetchone()==(1,)
        outputs=db.execute('SELECT source_json,status FROM analysis_outputs').fetchall()
        assert len(outputs)==1 and outputs[0][1]=='complete'
        assert json.loads(outputs[0][0])['text']==text
        assert db.execute('SELECT start,end FROM read_ranges WHERE book_id=?',(book,)).fetchall()==[(0,result['units'])]
    finally: db.close()

check(root/'reader.sqlite')
stored=Path(result['managedSource'])
assert stored.parent.name=='originals' and stored.parent.parent.name==root.name
assert hashlib.sha256((root/'originals'/stored.name).read_bytes()).hexdigest()==result['sourceSha256']
restored=Path(result['restoredDirectory'])
assert restored.parent.name=='restored-libraries' and restored.parent.parent.name==root.name
assert re.fullmatch(r'restore-[0-9]+',restored.name)
restored=root/'restored-libraries'/restored.name
assert (restored/'validated.json').is_file() and not (restored/'secrets').exists()
check(restored/'reader.sqlite')
assert hashlib.sha256((restored/'originals'/f'{result["book"]}.epub').read_bytes()).hexdigest()==result['sourceSha256']

def header(stream):
    raw=stream.read(4)
    assert len(raw)==4
    size,=struct.unpack('<I',raw)
    assert 2<=size<=8192
    data=stream.read(size)
    assert len(data)==size
    return json.loads(data.decode('utf-8'))
backup=Path(result['backup'])
assert backup.parent.name=='backup' and backup.parent.parent.name==root.name
with (root/'backup'/backup.name).open('rb') as stream,tempfile.TemporaryDirectory(prefix='bandu-aux-audit-',dir=root) as work:
    assert stream.read(8)==b'BANDU01\n'
    meta=header(stream)
    assert meta['format']=='bandu-library' and meta['schema']==21 and meta['secrets'] is False and meta['books']==1
    names=[]
    while True:
        entry=header(stream)
        if 'end' in entry:
            assert entry['end']==len(names)==2 and not stream.read(1)
            break
        name=entry['name']
        assert name in ('reader.sqlite',f'originals/{result["book"]}.epub') and name not in names
        assert 0<entry['length']<4*1024*1024
        data=stream.read(entry['length'])
        assert len(data)==entry['length'] and hashlib.sha256(data).hexdigest()==entry['sha256']
        names.append(name)
        if name=='reader.sqlite':
            path=Path(work)/name;path.write_bytes(data);check(path)
        else: assert entry['sha256']==result['sourceSha256']
images={}
for name in ('import-choice','auxiliary-note','final-image-page','report-directions','prepared-report'):
    data=(root/f'{name}.png').read_bytes()
    assert data.startswith(b'\x89PNG\r\n\x1a\n') and len(data)>1000
    images[name+'.png']=hashlib.sha256(data).hexdigest()
audit={'verified':True,'root':str(root),'schema':21,'units':result['units'],
       'canonicalSha256Utf8':result['canonicalSha256Utf8'],'sourceSha256':result['sourceSha256'],
       'auxiliaryTextAppended':False,'reportFocus':focus,'reportPreparedWithoutAi':True,
       'imageBoundariesVerified':True,'backupAndInspectedRestoreVerified':True,
       'realApiRequests':0,'images':images,'visualReviewRequired':True}
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
