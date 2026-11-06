"""Independent audit of an owned synthetic Markdown reader native run."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import sqlite3
import struct
import tempfile

from PIL import Image
from markdown_overlay_codec import read_overlay

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
parser.add_argument('--version',choices=['0.38.0','0.39.0'],default='0.38.0')
args=parser.parse_args()
root=args.root.resolve()
prefix='markdown-v039-' if args.version=='0.39.0' else 'markdown-v038-'
schema=23 if args.version=='0.39.0' else 22
assert root.drive.upper()=='D:' and root.name.startswith(prefix)
assert root.parent.name=='integration' and root.parent.parent.name=='artifacts'
assert not (root/'error.txt').exists()
result=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['version']==args.version and result['schema']==schema and result['syntheticOnly']
assert result['realApiRequests']==0 and result['sourceImageRemovedBeforeReading']
assert result['explicitPickerVerified'] and result['strictPreserved']
assert not (root/'inputs/river.png').exists()
assert len(result['books'])==2
books={r['id']:r for r in result['books']}
selected=result['selectedSource'];assert len(selected)==4 and selected[0] in books

def check(path,portable=False):
    db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(schema,)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        assert db.execute('SELECT COUNT(*) FROM books').fetchone()==(2,)
        assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT COUNT(*) FROM ai_explanations').fetchone()==(0,)
        assert db.execute('SELECT COUNT(*) FROM api_profiles').fetchone()==(0,)
        assert db.execute('SELECT book_id,version FROM markdown_format ORDER BY book_id').fetchall()==[(i,2 if schema>=23 else 1) for i in sorted(books)]
        texts={}
        for book,record in books.items():
            text=''.join(r[0] for r in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal',(book,)))
            assert len(text.encode('utf-16-le'))//2==record['units']
            assert hashlib.sha256(text.encode('utf-8')).hexdigest()==record['canonicalSha256Utf8']
            if portable:
                assert db.execute('SELECT path FROM books WHERE id=?',(book,)).fetchone()==(f'originals/{book}.md',)
            metadata=db.execute('SELECT config FROM markdown_blocks WHERE book_id=? ORDER BY ordinal',(book,)).fetchall()
            assert len(metadata)==1 and len(metadata[0][0])<262144
            overlay=read_overlay(metadata[0][0],0);assert overlay['syntax'][0]==[0,2]
            headings=[r for r in overlay['runs'] if json.loads(r[2])[0]==2 and json.loads(r[2])[1] is True]
            assert len(headings)==1 and headings[0][0]==0
            assert len(overlay['images'])==1
            image=overlay['images'][0];target='river.png' if book==selected[0] else 'missing.png'
            assert image[2]==target and text[image[0]:image[1]].startswith('![')
            asset=db.execute('SELECT bytes,sha256,notice FROM markdown_assets WHERE book_id=? AND target=?',(book,target)).fetchone()
            assert asset is not None and len(asset[0])==result['imageBytes']<8*1024*1024
            assert hashlib.sha256(asset[0]).hexdigest()==asset[1]==result['imageSha256']
            assert asset[2]==''
            picture=Image.open(io.BytesIO(asset[0]));picture.load();assert picture.size==(400,160)
            settings=db.execute('SELECT config FROM companion_settings WHERE book_id=?',(book,)).fetchone()
            if settings is not None:assert json.loads(settings[0]).get('strict',True) is True
            texts[book]=text
        assert db.execute('SELECT COUNT(*) FROM markdown_assets').fetchone()==(2,)
        assert db.execute('SELECT book_id,start,end,body FROM quotes').fetchall()==[tuple(selected)]
        book,a,b,body=selected
        assert texts[book].encode('utf-16-le')[a*2:b*2].decode('utf-16-le')==body
        assert '**等待**' in body and '*原因尚不明确*' in body
        assert any(x<=a and z>=b for x,z in db.execute('SELECT start,end FROM read_ranges WHERE book_id=?',(book,)))
        assert db.execute("SELECT COUNT(*) FROM reading_marks WHERE kind='highlight'").fetchone()==(1,)
        return texts
    finally:db.close()

texts=check(root/'reader.sqlite')
if schema>=23:
    assert result['legacyIndexesCompacted'] is True
    snapshot=Path(result['legacySnapshot'])
    assert snapshot.parent.name=='migration-backups' and snapshot.parent.parent.name==root.name
    assert re.fullmatch(r'reader-v22-[0-9]+\.sqlite',snapshot.name)
    snapshot=root/'migration-backups'/snapshot.name
    with sqlite3.connect(snapshot.as_uri()+'?mode=ro',uri=True) as old:
        assert old.execute('PRAGMA user_version').fetchone()==(22,)
        assert old.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert old.execute('SELECT book_id,version FROM markdown_format ORDER BY book_id').fetchall()==[(i,1) for i in sorted(books)]
        assert all(r[0].startswith('{') for r in old.execute('SELECT config FROM markdown_blocks'))
        assert old.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert old.execute('SELECT COUNT(*) FROM read_ranges').fetchone()==(0,)

for book,record in books.items():
    stored=Path(record['managedSource'])
    assert stored.parent.name=='originals' and stored.parent.parent.name==root.name
    assert re.fullmatch(r'[0-9]+-[0-9a-f]+\.md',stored.name)
    assert (root/'originals'/stored.name).read_text(encoding='utf-8')==texts[book]
restored=Path(result['restoredDirectory'])
assert restored.parent.name=='restored-libraries' and restored.parent.parent.name==root.name
assert re.fullmatch(r'restore-[0-9]+',restored.name)
restored=root/'restored-libraries'/restored.name
assert (restored/'validated.json').is_file() and not (restored/'secrets').exists()
check(restored/'reader.sqlite')
for book,text in texts.items():assert (restored/'originals'/f'{book}.md').read_text(encoding='utf-8')==text

def header(stream):
    raw=stream.read(4);assert len(raw)==4
    size,=struct.unpack('<I',raw);assert 2<=size<=8192
    data=stream.read(size);assert len(data)==size
    return json.loads(data.decode('utf-8'))
backup=Path(result['backup'])
assert backup.parent.name=='backup' and backup.parent.parent.name==root.name
with (root/'backup'/backup.name).open('rb') as stream,tempfile.TemporaryDirectory(prefix='markdown-audit-',dir=root) as temporary:
    assert stream.read(8)==b'BANDU01\n'
    meta=header(stream);assert meta['schema']==schema and meta['books']==2 and meta['secrets'] is False
    names=set()
    while True:
        entry=header(stream)
        if 'end' in entry:
            assert entry['end']==len(names)==3 and not stream.read(1);break
        name=entry['name'];assert name not in names and name in {'reader.sqlite',*(f'originals/{i}.md' for i in books)}
        assert 0<entry['length']<8*1024*1024
        data=stream.read(entry['length']);assert len(data)==entry['length'] and hashlib.sha256(data).hexdigest()==entry['sha256']
        names.add(name)
        if name=='reader.sqlite':
            path=Path(temporary)/name;path.write_bytes(data);check(path,portable=True)
        else:assert data.decode('utf-8')==texts[int(Path(name).stem)]
images={};pixels={}
for name in ['styled-reader','canonical-selection','missing-image','supplied-image']:
    path=root/f'{name}.png';image=Image.open(path).convert('RGB');assert image.width>=1000 and image.height>=600
    images[path.name]=hashlib.sha256(path.read_bytes()).hexdigest()
    crop=image.crop((40,150,int(image.width*.68),image.height-80))
    pixels[name]=sum(1 for r,g,b in crop.get_flattened_data() if abs(r-23)<3 and abs(g-108)<3 and abs(b-85)<3)
assert pixels['styled-reader']>4000 and pixels['supplied-image']>4000 and pixels['missing-image']<4000,pixels
audit={'verified':True,'root':str(root),'schema':schema,'books':2,'collectedAndSuppliedImages':2,
       'originalsAndCanonicalOffsetsPreserved':True,'rawMarkupQuotePreserved':True,'strictReadGrantVerified':True,
       'realApiRequests':0,'backupAndInspectedRestoreVerified':True,'credentialsExcluded':True,
       'images':images,'localImagePixelsInReaderBody':pixels,'visualReviewRequired':True}
assert not args.output.exists()
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
