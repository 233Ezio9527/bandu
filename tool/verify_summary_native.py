"""Independently verify owned summary UI/export/backup evidence."""
import argparse,hashlib,json,re,sqlite3,struct,tempfile
from pathlib import Path,PureWindowsPath
from contextlib import closing
from pypdf import PdfReader
from PIL import Image
p=argparse.ArgumentParser();p.add_argument('root',type=Path);p.add_argument('--output',type=Path,required=True);args=p.parse_args()
root=args.root.resolve();assert root.drive.upper()=='D:' and root.name.startswith('summary-v044-') and root.parent.name=='integration'
r=json.loads((root/'report.json').read_text(encoding='utf-8'));assert r['verified'] and r['realApiRequests']==0 and r['draftRestored'] and r['versions']==3

def owned(stored):
    parts=PureWindowsPath(stored).parts;at=parts.index(root.name);suffix=parts[at+1:]
    assert all(s not in ('.','..') and ':' not in s for s in suffix)
    result=root.joinpath(*suffix).resolve();assert result.is_relative_to(root);return result

def check(path,portable=False):
    with closing(sqlite3.connect(path.as_uri()+'?mode=ro',uri=True)) as db:
        assert db.execute('PRAGMA user_version').fetchone()==(26,)
        assert db.execute('PRAGMA quick_check').fetchone()==('ok',) and db.execute('PRAGMA foreign_key_check').fetchall()==[]
        assert db.execute('SELECT count(*) FROM books').fetchone()==(1,)
        assert db.execute('SELECT count(*) FROM ai_usage_attempts').fetchone()==(0,)
        assert db.execute('SELECT source_offset,font_size FROM reading_state WHERE book_id=?',(r['bookId'],)).fetchone()==(4,22)
        assert db.execute('SELECT body FROM quotes').fetchall()==[('银狐',)]
        source,path=db.execute('SELECT units,path FROM books').fetchone();text=''.join(b for b, in db.execute('SELECT body FROM blocks ORDER BY ordinal'))
        assert source==len(text.encode('utf-16-le'))//2 and text=='银狐在桥边等待旅人。这里是合成原文。'
        raw=text.encode('utf-8');assert db.execute('SELECT bytes,sha256 FROM original_fingerprints').fetchone()==(len(raw),hashlib.sha256(raw).hexdigest())
        if portable:assert path==f"originals/{r['bookId']}.txt"
        else:assert owned(path).read_bytes()==raw
        content,snapshot=db.execute('SELECT content,snapshot FROM idea_runs WHERE id=?',(r['runId'],)).fetchone();assert content==r['original']
        note=db.execute('SELECT body FROM ideas WHERE id=?',(r['ideaId'],)).fetchone()[0];assert json.loads(snapshot)['notes'][0]['body']==note
        rows=db.execute('SELECT body FROM idea_summary_edits ORDER BY id').fetchall();assert rows==[(r['first'],),(r['second'],),(r['first'],)]
        assert db.execute("SELECT count(*) FROM idea_drafts WHERE name LIKE 'summary-edit:%'").fetchone()==(0,)
        return raw
raw=check(root/'reader.sqlite');check(owned(r['restored'])/'reader.sqlite')
md=owned(r['markdown']).read_text(encoding='utf-8');data=json.loads(owned(r['json']).read_text(encoding='utf-8'))
assert [v['body'] for v in data['summaryEdits']]==[r['first'],r['second'],r['first']]
assert data['runs'][0]['content']==r['original'] and data['ideas'][0]['body'] in md
assert r['second'] in md and r['original'] in md
pdf=owned(r['pdf']);pages=PdfReader(pdf).pages;text=''.join(page.extract_text() or '' for page in pages)
text=re.sub(r'伴读\s*/\s*合成银狐','',text);text=re.sub(r'第\s*\d+\s*页','',text).replace('读者点子与总结整理稿','')
compact=''.join(text.split())
for body in [r['original'],r['first'],r['second'],data['ideas'][0]['body']]:assert ''.join(body.split()) in compact
assert compact.count('终点标记。')==1

def header(stream):
    length,=struct.unpack('<I',stream.read(4));assert 2<=length<=8192;return json.loads(stream.read(length))
with owned(r['backup']).open('rb') as stream,tempfile.TemporaryDirectory(dir=root,prefix='summary-audit-') as tmp:
    assert stream.read(8)==b'BANDU01\n';meta=header(stream);assert meta['schema']==26 and meta['secrets'] is False
    names=set()
    while True:
        h=header(stream)
        if 'end' in h:assert h['end']==len(names);break
        name=h['name'];assert name in {'reader.sqlite',f"originals/{r['bookId']}.txt"} and name not in names
        target=Path(tmp)/('db.sqlite' if name=='reader.sqlite' else 'source.txt');digest=hashlib.sha256();remaining=h['length']
        with target.open('xb') as dest:
            while remaining:
                chunk=stream.read(min(65536,remaining));assert chunk;dest.write(chunk);digest.update(chunk);remaining-=len(chunk)
        assert digest.hexdigest()==h['sha256']
        if name=='reader.sqlite':check(target,portable=True)
        else:assert target.read_bytes()==raw
        names.add(name)
    assert stream.read()==b'' and len(names)==2
images={}
for name in ['summary-first.png','summary-versions.png']:
    file=root/name
    with Image.open(file) as im:im.load();assert im.width>=1000 and im.height>=600
    images[name]=hashlib.sha256(file.read_bytes()).hexdigest()
audit={'verified':True,'schema':26,'manualVersions':3,'rawAndAiOriginalsPreserved':True,'draftRestored':True,'quotesAndProgressPreserved':True,'pdfPages':len(pages),'pdfBytes':pdf.stat().st_size,'pdfSha256':hashlib.sha256(pdf.read_bytes()).hexdigest(),'markdownJsonBackupAndRestoreVerified':True,'realApiRequests':0,'profilePeakRssMiB':r['peakRssMiB'],'profileIsNotReleasePrivateCommit':True,'images':images,'visualReviewRequired':True}
assert not args.output.exists();args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8');print(json.dumps(audit,ensure_ascii=False))
