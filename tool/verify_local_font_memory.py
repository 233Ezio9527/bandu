"""Audit the explicitly added font workload; do not label it identical input."""
import hashlib
import json
import sqlite3


def audit_local_font(root, report):
    assert root.name.startswith(('bandu-full-v040-','bandu-full-v041-', 'bandu-full-v043-', 'bandu-full-v044-')) and report['input']['localFontUi'] is True
    fixture = json.loads((root/'local-font-input.json').read_text(encoding='utf-8'))
    probe = json.loads((root/'local-font-probe.json').read_text(encoding='utf-8'))
    assert fixture['synthetic'] and probe['synthetic'] and probe['verified']
    assert probe['mainPreferencesAndReadsPreserved'] and probe['realApiRequests'] == 0
    assert probe['engineFontsRetainedUntilProcessExit'] is True
    assert probe['admittedBytes'] == probe['fontBytes'] == fixture['fontBytes'] == 10596336
    assert probe['admittedBytes'] <= 64*1024*1024
    assert probe['targets'] == [0,10000000,19990000,0] and len(probe['positions']) == 4
    assert all(abs(a-b)<=120 for a,b in zip(probe['positions'],probe['targets']))
    font = (root/'local-font-input.ttf').read_bytes()
    digest = hashlib.sha256(font).hexdigest()
    assert len(font) == fixture['fontBytes'] and digest == fixture['fontSha256']
    assert probe['fontId'] == 'local:' + digest
    db = sqlite3.connect((root/'reader.sqlite').as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone() == (26 if root.name.startswith('bandu-full-v044-') else 25 if root.name.startswith(('bandu-full-v041-','bandu-full-v043-')) else 24,)
        assert db.execute('SELECT id,name,bytes FROM local_fonts').fetchall() == [(probe['fontId'],'合成内存字体.ttf',font)]
        options = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=1').fetchone()[0])
        assert options.get('font','sans') == 'sans'
    finally:
        db.close()
    for cycle in range(4):
        for state, count in [('open',1),('closed',0)]:
            phases = [p for p in report['phases'] if p['name']==f'local-font-reader-{state}-{cycle}']
            assert len(phases)==1 and phases[0]['localFontProbePages']==count
    for name in ('local-font-before','local-font-registered'):
        assert sum(p['name']==name for p in report['phases'])==1
    return {'verified':True,'registeredOnceBytes':len(font),'fontSha256':digest,'cycles':4,
            'mainPreferencesAndReadsPreserved':True,'realApiRequests':0,
            'limit':'Engine fonts stay registered until process exit; this bounds encoded font admission, not all native glyph-cache RAM.'}
