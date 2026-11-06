"""Audit a bounded, owned Markdown scratch library inside the full-app probe."""
import hashlib
import json
from pathlib import Path
import sqlite3

from PIL import Image
from markdown_overlay_codec import read_overlay


def audit_markdown(root,report):
    assert root.name.startswith(('bandu-full-v038-','bandu-full-v039-', 'bandu-full-v040-', 'bandu-full-v041-', 'bandu-full-v043-', 'bandu-full-v044-')) and report['input']['markdownUi'] is True
    source=json.loads((root/'markdown-input.json').read_text(encoding='utf-8'))
    probe=json.loads((root/'markdown-probe.json').read_text(encoding='utf-8'))
    assert source['synthetic'] and probe['synthetic'] and probe['realApiRequests']==0
    assert source['sourceUnits']==probe['sourceUnits']==20000000 and probe['sourceBlocks']>4000
    assert probe['cycles']==4 and probe['targets']==[0,10000000,19990000,0]
    assert len(probe['positions'])==4 and all(abs(a-b)<=120 for a,b in zip(probe['targets'],probe['positions']))
    assert probe['parseBatchBlocks']==32 and probe['windowBlocks']==2
    assert all(probe[k] for k in ('sourcePreserved','canonicalOffsetsPreserved','mainLedgerPreserved','mainSettingsPreserved','mainReadRangesPreserved'))
    assert probe['mountedPagesAfterClose']==probe['mountedImagesAfterClose']==0
    assert probe['forcedGc'] is False and probe['globalCacheCleared'] is False
    assert len(probe['cacheBytesOpen'])==len(probe['cacheBytesClosed'])==4
    assert all(n<=probe['cacheBytesBefore'] for n in probe['cacheBytesClosed'])
    assert probe['cacheBytesOpen'][0]>probe['cacheBytesBefore'] and probe['cacheBytesOpen'][3]>probe['cacheBytesBefore']
    for name,prefix in [('source.md','source'),('stress.png','image')]:
        path=root/'markdown-input'/name
        assert path.stat().st_size==source[prefix+'Bytes']
        with path.open('rb') as stream:digest=hashlib.file_digest(stream,'sha256').hexdigest()
        assert digest==source[prefix+'Sha256']==probe[prefix+'Sha256']
    image=Image.open(root/'markdown-input/stress.png');image.load()
    assert list(image.size)==source['imageDimensions']==[2048,1024]
    assert 6*1024*1024<source['imageBytes']<8*1024*1024
    scratch=root/'markdown-scratch'
    db=sqlite3.connect((scratch/'reader.sqlite').as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==((26 if root.name.startswith('bandu-full-v044-') else 25 if root.name.startswith(('bandu-full-v041-','bandu-full-v043-')) else 24 if root.name.startswith('bandu-full-v040-') else 23 if root.name.startswith('bandu-full-v039-') else 22),)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        assert db.execute('SELECT COUNT(*) FROM books').fetchone()==(1,)
        book,path,units,blocks=db.execute('SELECT id,path,units,blocks FROM books').fetchone()
        assert units==20000000 and blocks==probe['sourceBlocks']
        original=Path(path).resolve();assert original.parent==scratch/'originals'
        with original.open('rb') as stream:assert hashlib.file_digest(stream,'sha256').hexdigest()==source['sourceSha256']
        assert db.execute('SELECT version FROM markdown_format WHERE book_id=?',(book,)).fetchone()==((2 if root.name.startswith(('bandu-full-v039-','bandu-full-v040-', 'bandu-full-v041-', 'bandu-full-v043-', 'bandu-full-v044-')) else 1),)
        assert db.execute('SELECT COUNT(*) FROM markdown_blocks').fetchone()==(blocks,)
        digest=hashlib.sha256();cursor=0;image_count=run_count=syntax_count=0
        for ordinal,start,body,config in db.execute('''SELECT b.ordinal,b.start,b.body,m.config FROM blocks b
            JOIN markdown_blocks m ON m.book_id=b.book_id AND m.ordinal=b.ordinal
            WHERE b.book_id=? ORDER BY b.ordinal''',(book,)):
            assert start==cursor and 0<len(body.encode('utf-16-le'))//2<=4096
            digest.update(body.encode('utf-8'));end=start+len(body.encode('utf-16-le'))//2
            assert len(config)<262144
            overlay=read_overlay(config,start)
            for kind in ('runs','syntax','images'):
                assert len(overlay[kind])<=4096
                for entry in overlay[kind]:assert start<=entry[0]<entry[1]<=end
            run_count+=len(overlay['runs']);syntax_count+=len(overlay['syntax']);image_count+=len(overlay['images'])
            if ordinal==0:assert overlay['images'][0][2]=='stress.png'
            cursor=end
        assert cursor==20000000 and digest.hexdigest()==source['sourceSha256']
        assert run_count>100000 and syntax_count>200000 and image_count==1
        assert db.execute('SELECT COUNT(*) FROM markdown_assets').fetchone()==(1,)
        asset=db.execute('SELECT target,bytes,sha256,notice FROM markdown_assets').fetchone()
        assert asset[0]=='stress.png' and len(asset[1])==source['imageBytes'] and asset[2]==source['imageSha256'] and asset[3]==''
        assert hashlib.sha256(asset[1]).hexdigest()==source['imageSha256']
        for table in ('ai_explanations','ai_usage_attempts','api_profiles','read_ranges'):
            assert db.execute(f'SELECT COUNT(*) FROM {table}').fetchone()==(0,)
    finally:db.close()
    phases=report['phases']
    for cycle in range(4):
        for state in ('open','closed'):
            match=[p for p in phases if p['name']==f'markdown-reader-{state}-{cycle}']
            assert len(match)==1 and match[0]['markdownProbePages']==(1 if state=='open' else 0)
            if state=='closed':assert match[0]['markdownImageWidgets']==0
    assert all(any(p['name']==name for p in phases) for name in ('markdown-import-before','markdown-import-complete'))
    return {'verified':True,'sourceUnits':cursor,'sourceBlocks':blocks,'styles':run_count,'syntaxRanges':syntax_count,
            'imageBytes':source['imageBytes'],'cacheBytesClosed':probe['cacheBytesClosed'],
            'databaseBytes':(scratch/'reader.sqlite').stat().st_size,'realApiRequests':0}
