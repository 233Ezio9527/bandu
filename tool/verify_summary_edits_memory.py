"""Independent bounded audit of the synthetic manual-summary workload."""
import json
import sqlite3

def audit_summary_edits(root,report):
    probe=json.loads((root/'summary-edits-probe.json').read_text(encoding='utf-8'))
    assert probe['verified'] and probe['synthetic'] and probe['realApiRequests']==0
    assert report['input']['summaryEditsUi'] is True
    assert probe['seededEdits']==1000 and probe['finalEdits']==1004 and probe['cycles']==4
    assert probe['boundedHistoryPage']==20 and probe['longBodyUnits']<=64000
    assert probe['savedIds']==[1001,1002,1003,1004] and probe['originalPreserved']
    for cycle in range(4):
        for state,count in [('open',1),('closed',0)]:
            phases=[p for p in report['phases'] if p['name']==f'summary-editor-{state}-{cycle}']
            assert len(phases)==1 and phases[0]['summaryEditorPages']==count
    assert all(p['summaryEditorPages']==0 for p in report['phases'] if p['name'].startswith('shelf-return-') or p['name']=='shelf-idle')
    with sqlite3.connect((root/'reader.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('PRAGMA user_version').fetchone()==(26,)
        row=db.execute('SELECT content,snapshot FROM idea_runs WHERE id=?',(probe['runId'],)).fetchone()
        assert row[0]=='合成 AI 总结：银狐的线索仍需原文验证。'
        raw=json.loads(row[1])['notes'][0]
        assert raw['id']==probe['ideaId'] and raw['body']==db.execute('SELECT body FROM ideas WHERE id=?',(raw['id'],)).fetchone()[0]
        ids=[]
        for id,run,body in db.execute('SELECT id,run_id,body FROM idea_summary_edits ORDER BY id'):
            assert run==probe['runId'] and 0<len(body.encode('utf-16-le'))//2<=64000
            if id>=1001:assert body.endswith(f'本轮整理 {id-1001}')
            ids.append(id)
        assert ids==list(range(1,1005))
        assert db.execute("SELECT count(*) FROM idea_drafts WHERE name=?",(f"summary-edit:{probe['runId']}",)).fetchone()==(0,)
    return {'verified':True,'seededVersions':1000,'savedVersions':4,'cycles':4,'maxBodyUnits':probe['longBodyUnits'],'historyPage':20,'realApiRequests':0,'pdfMemoryIncluded':False}
