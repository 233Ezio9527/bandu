"""Prepare one trusted synthetic large book for the separate summary follow-up Release workload."""
import argparse,hashlib,json,shutil,sqlite3
from pathlib import Path
from contextlib import closing
p=argparse.ArgumentParser();p.add_argument('--output',type=Path,required=True);p.add_argument('--synthetic-source',type=Path,required=True);a=p.parse_args()
root=a.output.resolve();source=a.synthetic_source.resolve();m=json.loads((source/'report.json').read_text(encoding='utf-8'))
assert root.drive.upper()=='D:' and root.name.startswith('bandu-full-v048-history')
assert m['verified'] and m['units']==20000000 and m['realRequests']==0
root.mkdir(exist_ok=False);(root/'originals').mkdir();original=root/'originals/probe.txt';shutil.copyfile(source/'originals/navigation-20m.txt',original)
with original.open('rb') as stream:digest=hashlib.file_digest(stream,'sha256').hexdigest()
assert original.stat().st_size==56800000 and digest=='68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
with closing(sqlite3.connect((source/'reader.sqlite').as_uri()+'?mode=ro',uri=True)) as old,closing(sqlite3.connect(root/'reader.sqlite')) as db:
    old.backup(db);assert db.execute('PRAGMA user_version').fetchone()==(12,) and db.execute('SELECT count(*) FROM books').fetchone()==(1,)
    tables={r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    for name in ['idea_runs','ideas','ai_explanations','ai_drafts','api_profiles','chapter_undo','chapter_undo_meta','reading_visits','read_ranges','quotes','reading_marks']:
        if name in tables:db.execute('DELETE FROM '+name)
    db.execute('UPDATE books SET title=?,path=? WHERE id=1',('历史权限内存样本',str(original)))
    db.execute('UPDATE reading_state SET source_offset=0,chapter_ordinal=0 WHERE book_id=1')
    db.execute('UPDATE book_library SET trashed=0,sort_key=0 WHERE book_id=1')
    db.execute('INSERT OR REPLACE INTO reading_options VALUES(1,?)',(json.dumps({'experience':{'autoEnabled':False},'textFilters':[]}),))
    settings={'profileId':'synthetic047','strict':True,'intents':['理解情节'],'prompt':'','length':'适中','tone':'轻松朋友','extension':'适当补充','historicalRead':False,'recall':False}
    db.execute('INSERT OR REPLACE INTO companion_settings VALUES(1,?)',(json.dumps(settings,ensure_ascii=False),))
    db.commit()
(root/'original-before.json').write_text(json.dumps({'bytes':original.stat().st_size,'sha256':digest,'measuredBeforeDiagnosticAppStarted':True}),encoding='utf-8')
marker={'synthetic':True,'schema':12,'books':1,'largeBookUnits':20000000,'realRequests':0,'cycles':4,'summaryOnly':True,'historyVisibility':True,'summaryCycles':4,'fixture':str(root)}
(root/'memory-probe-input.json').write_text(json.dumps(marker,indent=2),encoding='utf-8');print(json.dumps(marker))
