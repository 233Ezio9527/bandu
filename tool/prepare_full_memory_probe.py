"""Prepare a disposable, entirely synthetic library. Never reads user app data."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import zipfile

parser = argparse.ArgumentParser()
parser.add_argument('--output', required=True)
parser.add_argument('--synthetic-source', required=True)
parser.add_argument('--highlights', type=int, default=0, choices=[0, 5000])
parser.add_argument('--cycles', type=int, default=4, choices=[4, 30])
parser.add_argument('--usage-records', type=int, default=0, choices=[0, 10000])
parser.add_argument('--quota-ui', action='store_true')
parser.add_argument('--analysis-ui', action='store_true')
parser.add_argument('--report-ui', action='store_true')
parser.add_argument('--idea-ui', action='store_true')
parser.add_argument('--epub-notes', action='store_true')
parser.add_argument('--report-access', action='store_true')
parser.add_argument('--fallback-ui', action='store_true')
parser.add_argument('--markdown-ui', action='store_true')
parser.add_argument('--local-font-ui', action='store_true')
parser.add_argument('--original-identity', action='store_true')
parser.add_argument('--v1-completion-ui', action='store_true')
args = parser.parse_args()
if args.local_font_ui and not (args.report_ui and args.idea_ui):
    parser.error('--local-font-ui requires --report-ui and --idea-ui')
if args.original_identity and not (args.report_ui and args.idea_ui):
    parser.error('--original-identity requires --report-ui and --idea-ui')
if args.markdown_ui and not (args.report_ui and args.idea_ui):
    parser.error('--markdown-ui requires --report-ui and --idea-ui')
if args.fallback_ui and not (args.report_ui and args.idea_ui):
    parser.error('--fallback-ui requires --report-ui and --idea-ui')
if args.report_access and not (args.report_ui and args.idea_ui):
    parser.error('--report-access requires --report-ui and --idea-ui')
if args.epub_notes and not args.idea_ui:
    parser.error('--epub-notes requires --idea-ui')
if args.report_ui and not args.analysis_ui:
    parser.error('--report-ui requires --analysis-ui')
if args.quota_ui and args.usage_records != 10000:
    parser.error('--quota-ui requires --usage-records 10000')
root = Path(args.output).resolve()
source = Path(args.synthetic_source).resolve()
if args.v1_completion_ui:
    owned_parent = Path('D:/codex-toolchains/benchmarks').resolve()
    if root.parent != owned_parent or not root.name.startswith('bandu-full-v058-'):
        parser.error('--v1-completion-ui requires a fresh D:/codex-toolchains/benchmarks/bandu-full-v058-* directory')
# Explicit known integration-fixture marker; arbitrary app libraries are rejected.
report = json.loads((source / 'report.json').read_text(encoding='utf-8'))
if not report.get('verified') or report.get('units') != 20_000_000 or report.get('realRequests') != 0:
    raise ValueError('Expected the verified synthetic navigation fixture')
root.mkdir(parents=True, exist_ok=False)
(root / 'originals').mkdir()
original = root / 'originals' / 'probe.txt'
shutil.copyfile(source / 'originals' / 'navigation-20m.txt', original)
with sqlite3.connect((source / 'reader.sqlite').as_uri() + '?mode=ro', uri=True) as old:
    db = sqlite3.connect(root / 'reader.sqlite')
    old.backup(db)
assert db.execute('pragma user_version').fetchone()[0] == 12
assert db.execute('select count(*) from books').fetchone()[0] == 1
db.execute('update books set title=?,path=? where id=1', ('内存诊断主书', str(original)))
db.execute('update reading_state set source_offset=0,chapter_ordinal=0 where book_id=1')
db.execute('delete from api_profiles')
db.execute('delete from ai_drafts')
db.execute('delete from ai_explanations')
db.execute('delete from chapter_undo')
db.execute('delete from chapter_undo_meta')
db.execute('delete from reading_visits')
db.execute('update book_library set sort_key=0 where book_id=1')
db.execute('insert or replace into reading_options values(1,?)',
           (json.dumps({'experience': {'autoEnabled': False}, 'textFilters': []}),))
settings = {'profileId': None, 'strict': True, 'intents': ['理解情节'],
            'prompt': '', 'length': '适中', 'tone': '轻松朋友', 'extension': '适当补充',
            'historicalRead': False, 'recall': False,
            'experience': {'autoEnabled': False}, 'textFilters': []}
db.execute('insert or replace into companion_settings values(1,?)',
           (json.dumps(settings, ensure_ascii=False),))

db.execute('delete from reading_marks')
db.execute('delete from quotes')
if args.highlights:
    for fraction in (0, .25, .5, .75, .99):
        base, text = db.execute('select start,body from blocks where book_id=1 and start<=? order by start desc limit 1', (int(20_000_000 * fraction),)).fetchone()
        assert len(text) >= 3000
        for i in range(1000):
            at = i * 3
            start = base + len(text[:at].encode('utf-16-le')) // 2
            body = text[at]
            end = start + len(body.encode('utf-16-le')) // 2
            quote = db.execute('insert into quotes(book_id,start,end,body) values(1,?,?,?)', (start, end, body)).lastrowid
            db.execute("insert into reading_marks(book_id,kind,start,end,body,label,note,created,updated,quote_id) values(1,'highlight',?,?,'','','','','',?)", (start, end, quote))
    assert db.execute('select count(*) from quotes').fetchone()[0] == args.highlights
tiny = '这是仅用于测量书架元数据的生成样本。\n'
for i in range(2, 1001):
    path = root / 'originals' / f'{i}.txt'
    path.write_text(tiny, encoding='utf-8', newline='')
    db.execute('insert into books values(?,?,?,?,?,?,?)',
               (i, f'书架样本 {i:04}', str(path), len(tiny), 1, 'ready', 'text'))
    db.execute('insert into blocks values(?,?,?,?)', (i, 0, 0, tiny))
    db.execute('insert into book_library(book_id,sort_key) values(?,?)', (i, i))
profile = {'id': 'memory-local', 'name': '本地生成样本·无网络',
           'baseUrl': 'https://example.invalid/v1', 'model': 'no-network'}
body = '\n\n'.join(f'### 本地样本 {i}\n\n这是一段生成的 **Markdown**，用于测量历史解释的展开和回收。' for i in range(80))
source_text = db.execute('select body from blocks where book_id=1 and ordinal=0').fetchone()[0][:20]
for i in range(1, 1001):
    db.execute('''insert into ai_explanations
        (id,book_id,start,end,source,profile,settings,created,content,status,topic_id)
        values(?,1,0,?,?,?,?,?,?,'complete',?)''',
        (i, len(source_text), source_text, json.dumps(profile, ensure_ascii=False),
         json.dumps(settings, ensure_ascii=False), datetime.datetime.now(datetime.timezone.utc).isoformat(), body, i))
db.commit()
assert db.execute('pragma integrity_check').fetchone()[0] == 'ok'
assert not list(db.execute('pragma foreign_key_check'))
db.close()
with original.open('rb') as stream:
    original_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
(root / 'original-before.json').write_text(json.dumps({
    'path': str(original), 'bytes': original.stat().st_size,
    'sha256': original_hash, 'measuredBeforeDiagnosticAppStarted': True,
}, ensure_ascii=False, indent=2), encoding='utf-8')
marker = {'synthetic': True, 'schema': 12, 'books': 1000, 'largeBookUnits': 20_000_000,
          'historyRecords': 1000, 'realRequests': 0, 'fixture': str(root),
          'highlights': args.highlights, 'cycles': args.cycles,
          'compactCycles': args.cycles == 30 or args.idea_ui, 'usageRecords': args.usage_records,
          'quotaUi':args.quota_ui,'analysisUi':args.analysis_ui,'reportUi':args.report_ui,'ideaUi':args.idea_ui,'summaryEditsUi':args.idea_ui}
if args.epub_notes:
    marker['epubNotes']=True
    text='银狐沿河行走。广告片段。'*45000
    assert len(text)==540000
    resource=('<html><body><aside id="note"><p>'+text+'</p></aside></body></html>').encode('utf-8')
    auxiliary=root/'auxiliary-fixture.epub'
    with zipfile.ZipFile(auxiliary,'w',compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('mimetype',b'application/epub+zip',compress_type=zipfile.ZIP_STORED)
        archive.writestr('META-INF/container.xml','<container><rootfiles><rootfile full-path="OEBPS/book.opf"/></rootfiles></container>')
        archive.writestr('OEBPS/book.opf','<package><manifest><item id="body" href="body.xhtml" media-type="application/xhtml+xml"/><item id="notes" href="notes.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="body"/></spine></package>')
        archive.writestr('OEBPS/body.xhtml','<html><body><p>合成诊断正文</p></body></html>')
        archive.writestr('OEBPS/notes.xhtml',resource)
    assert len(resource)<2*1024*1024
    (root/'epub-note-input.json').write_text(json.dumps({'synthetic':True,'sourceUnits':len(text),
        'resourceBytes':len(resource),'sha256':hashlib.sha256(auxiliary.read_bytes()).hexdigest()},ensure_ascii=False,indent=2),encoding='utf-8')
if args.report_access:
    marker['reportAccess']=True
if args.fallback_ui:
    marker['fallbackUi']=True
if args.markdown_ui:
    import random
    from PIL import Image
    marker['markdownUi']=True
    inputs=root/'markdown-input';inputs.mkdir()
    prefix='# 合成 Markdown 内存样本\n\n![插图](stress.png)\n\n'
    paragraph='银狐**等候**旅人，*仍需观察*。\n\n'
    remaining=20000000-len(prefix)
    markdown=inputs/'source.md'
    with markdown.open('w',encoding='utf-8',newline='') as stream:
        stream.write(prefix)
        while remaining:
            chunk=(paragraph*4096)[:min(remaining,len(paragraph)*4096)]
            stream.write(chunk);remaining-=len(chunk)
    noise=random.Random(38).randbytes(2048*1024*3)
    image=inputs/'stress.png';Image.frombytes('RGB',(2048,1024),noise).save(image,format='PNG')
    del noise
    assert image.stat().st_size<8*1024*1024
    def digest(path):
        with path.open('rb') as stream:return hashlib.file_digest(stream,'sha256').hexdigest()
    (root/'markdown-input.json').write_text(json.dumps({'synthetic':True,'sourceUnits':20000000,
        'sourceBytes':markdown.stat().st_size,'sourceSha256':digest(markdown),
        'imageBytes':image.stat().st_size,'imageSha256':digest(image),'imageDimensions':[2048,1024],
        'imageDescription':'Deterministic synthetic RGB noise PNG; not a real illustration.'},indent=2),encoding='utf-8')
if args.local_font_ui:
    marker['localFontUi']=True
    font=Path(__file__).resolve().parent.parent/'assets/fonts/BanduReportSC-Regular.ttf'
    shutil.copyfile(font,root/'local-font-input.ttf')
    (root/'local-font-input.json').write_text(json.dumps({'synthetic':True,'fontBytes':font.stat().st_size,
        'fontSha256':hashlib.sha256(font.read_bytes()).hexdigest(),'source':'Bundled licensed test font, explicitly copied to this owned diagnostic root.'},indent=2),encoding='utf-8')
if args.original_identity:
    marker['originalIdentity']=True
    marker['originalIdentityCandidates']=True
if args.v1_completion_ui:
    from PIL import Image, ImageDraw
    marker['v1CompletionUi']=True
    inputs=root/'v1-ui-input';inputs.mkdir()
    cover=inputs/'cover.png'
    image=Image.new('RGB',(1600,1200),(32,64,96))
    draw=ImageDraw.Draw(image)
    for band in range(24):
        draw.rectangle((0,band*50,1599,band*50+49),fill=((band*11)%256,(band*17)%256,(band*23)%256))
    image.save(cover,format='PNG')
    image.close()
    # Small valid PDF, generated here without reading any external document.
    content=b'BT /F1 24 Tf 72 700 Td (Synthetic V1 preview fixture.) Tj ET'
    objects=[
        b'<< /Type /Catalog /Pages 2 0 R >>',
        b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
        b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        b'<< /Length '+str(len(content)).encode()+b' >>\nstream\n'+content+b'\nendstream',
    ]
    pdf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n');offsets=[0]
    for index,obj in enumerate(objects,1):
        offsets.append(len(pdf));pdf.extend(str(index).encode()+b' 0 obj\n'+obj+b'\nendobj\n')
    xref=len(pdf);pdf.extend(b'xref\n0 6\n0000000000 65535 f \n')
    for offset in offsets[1:]:pdf.extend(f'{offset:010d} 00000 n \n'.encode())
    pdf.extend(b'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n'+str(xref).encode()+b'\n%%EOF\n')
    document=inputs/'preview.pdf';document.write_bytes(pdf)
    (root/'v1-ui-input.json').write_text(json.dumps({
        'synthetic':True,'realRequests':0,'cycles':args.cycles,
        'cover':{'file':'cover.png','bytes':cover.stat().st_size,'sha256':hashlib.sha256(cover.read_bytes()).hexdigest(),'width':1600,'height':1200},
        'pdf':{'file':'preview.pdf','bytes':document.stat().st_size,'sha256':hashlib.sha256(document.read_bytes()).hexdigest(),'pages':1},
        'scope':'Owned generated fixtures. Preview/crop dialogs use callback navigation, cancel import and never publish a new book or cover.',
    },ensure_ascii=False,indent=2),encoding='utf-8')
(root / 'memory-probe-input.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(marker, ensure_ascii=True))
