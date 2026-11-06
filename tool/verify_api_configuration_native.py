"""Audit only the owned synthetic native API-configuration fixture."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = args.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('api-config-v032-')
result = json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['version']=='0.32.0' and result['metadataCalls']==1
assert result['realGenerationRequests']==0 and result['allModels']==1000
assert all(result[k] is True for k in ('taskPromptsSaved','strictScopeUnchanged','backupRoundTrip','keysExcluded'))
assert not (root/'error.txt').exists()
with (root/'originals/book.txt').open('rb') as stream:
    assert hashlib.file_digest(stream,'sha256').hexdigest()==result['sourceSha256']
db=sqlite3.connect((root/'reader.sqlite').as_uri()+'?mode=ro',uri=True)
try:
    assert db.execute('PRAGMA user_version').fetchone()==(19,)
    assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
    assert db.execute('SELECT COUNT(*) FROM books').fetchone()==(1,)
    assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone()==(0,)
    assert db.execute('SELECT COUNT(*) FROM read_ranges').fetchone()==(0,)
    profile=json.loads(db.execute('SELECT config FROM api_profiles').fetchone()[0])
    assert profile['model']=='synthetic-0999'
    assert profile['pricing']==result['priceInputs']
    assert profile['pricing']['model']==profile['model']
    assert profile['pricing']['inputMicroPerMillion']==2500000
    assert profile['pricing']['outputMicroPerMillion']==8000000
    settings=json.loads(db.execute('SELECT config FROM companion_settings').fetchone()[0])
    assert settings['strict'] is True and settings['prompt']=='关注动物种族'
    assert settings['taskPrompts']=={'explanation':'先解释人物动机，再说明哪些结论只是推测。'}
finally:
    db.close()
images={}
for name in ('task-prompts.png','model-picker.png','manual-prices.png'):
    image=root/name
    data=image.read_bytes()
    assert data.startswith(b'\x89PNG\r\n\x1a\n') and len(data)>1000
    images[name]=hashlib.sha256(data).hexdigest()
audit={'verified':True,'root':str(root),'realGenerationRequests':0,
       'explicitSyntheticMetadataRequests':1,'sourcePreserved':True,
       'settingsAndPricesVerifiedFromDatabase':True,'readScopeUnchanged':True,
       'screenshots':images,'visualReviewRecordedSeparately':True}
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
