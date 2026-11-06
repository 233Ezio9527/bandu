"""Independently audit an owned EPUB navigation fixture and portable backup."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
import struct

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('epub-navigation-v034-')
evidence=json.loads((root/'navigation-evidence.json').read_text(encoding='utf-8'))
assert evidence['version']=='0.34.0' and evidence['syntheticOnly'] and evidence['externalAiCalls']==0

def check(path):
    db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(21,)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        book=evidence['book']
        text=''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)))
        units=len(text.encode('utf-16-le'))//2
        assert units==evidence['units']
        def offset(s): return len(text[:text.index(s)].encode('utf-16-le'))//2
        toc=db.execute('SELECT ordinal,parent,depth,title FROM epub_navigation WHERE book_id=? ORDER BY ordinal',(book,)).fetchall()
        assert toc==[(0,None,0,'第一部分'),(1,0,1,'河岸开篇'),(2,0,1,'注释所在位置'),(3,0,1,'失效链接')]
        assert db.execute("SELECT start FROM epub_anchors WHERE book_id=? AND fragment='note'",(book,)).fetchone()==(offset('注释所在位置'),)
        assert db.execute("SELECT start FROM epub_anchors WHERE book_id=? AND fragment='missing'",(book,)).fetchone() is None
        links=db.execute('SELECT start,end,fragment,noteref FROM epub_links WHERE book_id=? ORDER BY start',(book,)).fetchall()
        assert len(links)==2
        encoded=text.encode('utf-16-le')
        assert encoded[links[0][0]*2:links[0][1]*2].decode('utf-16-le')=='查看注释'
        assert links[0][2:]==('note',1) and links[1][2:]==('opening',0)
        assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT COUNT(*) FROM ai_explanations').fetchone()==(0,)
        ranges=db.execute('SELECT start,end FROM read_ranges WHERE book_id=?',(book,)).fetchall()
        assert sum(b-a for a,b in ranges)<units//2
        assert not any(a<=units//2<b for a,b in ranges)
        return db.execute('SELECT path FROM books WHERE id=?',(book,)).fetchone()[0],units
    finally: db.close()

source,units=check(root/'reader.sqlite')
# Native tests use a temporary ASCII drive alias, removed after completion.
# Rebase only the explicitly owned fixture suffix; never follow a stored path.
stored_source=Path(source)
assert stored_source.parts[-4:-1]==(root.name,'managed','originals')
original=root/'managed'/'originals'/stored_source.name
assert hashlib.sha256(original.read_bytes()).hexdigest()==evidence['sourceSha256']
stored_backup=Path(evidence['backup'])
assert stored_backup.parent.name=='backup' and stored_backup.parent.parent.name==root.name
backup=root/'backup'/stored_backup.name
def header(stream):
    raw=stream.read(4)
    assert len(raw)==4
    size,=struct.unpack('<I',raw)
    assert 2<=size<=8192
    raw=stream.read(size)
    assert len(raw)==size
    return json.loads(raw.decode('utf-8'))
with backup.open('rb') as stream, tempfile.TemporaryDirectory(prefix='bandu-nav-audit-',dir=root) as work:
    assert stream.read(8)==b'BANDU01\n'
    meta=header(stream)
    assert meta['format']=='bandu-library' and meta['version']==1 and meta['schema']==21
    assert meta['books']==1 and meta['secrets'] is False
    names=[]
    while True:
        entry=header(stream)
        if 'end' in entry:
            assert entry['end']==len(names)==2 and stream.read(1)==b''
            break
        name=entry['name']
        assert name in ('reader.sqlite',f'originals/{evidence["book"]}.epub') and name not in names
        assert 0<entry['length']<2*1024*1024
        data=stream.read(entry['length'])
        assert len(data)==entry['length'] and hashlib.sha256(data).hexdigest()==entry['sha256']
        names.append(name)
        if name=='reader.sqlite':
            target=Path(work)/'reader.sqlite'
            target.write_bytes(data)
            check(target)
        else:
            assert entry['sha256']==evidence['sourceSha256']
images={}
for name in ('hierarchical-directory.png','note-destination.png','returned-to-reading.png'):
    data=(root/name).read_bytes()
    assert data.startswith(b'\x89PNG\r\n\x1a\n') and len(data)>1000
    images[name]=hashlib.sha256(data).hexdigest()
result={'verified':True,'root':str(root),'schema':21,'canonicalUnits':units,
        'navigationEntries':4,'links':2,'externalAiCalls':0,'backupVerified':True,
        'sourceSha256':evidence['sourceSha256'],'images':images,'visualReviewRequired':True}
args.output.write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(result,ensure_ascii=False))
