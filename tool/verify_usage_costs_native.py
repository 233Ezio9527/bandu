"""Independent audit of an owned schema20 native usage-cost fixture."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

parser=argparse.ArgumentParser()
parser.add_argument('root',type=Path)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.root.resolve()
assert root.drive.upper()=='D:' and root.name.startswith('usage-costs-v033-')
result=json.loads((root/'result.json').read_text(encoding='utf-8'))
assert result['version']=='0.33.0' and result['schema']==20
assert result['realApiRequests']==0 and result['simulatedGenerationRequests']==2
assert result['attempts']==3 and result['providerTotal']==253
assert result['providerInput']==200 and result['providerOutput']==40
assert result['currencies']==['0.000260 CNY','0.000260 USD']
assert result['pricedAttempts']==2 and result['unknownPriceOrSplitAttempts']==1
assert all(result[k] is True for k in ('historicalPricesPreserved','backupPreserved',
    'legacyMissingCountsPreserved','noReadPermissionAdded'))
assert not (root/'error.txt').exists()
with (root/'originals/book.txt').open('rb') as stream:
    assert hashlib.file_digest(stream,'sha256').hexdigest()==result['sourceSha256']
def check(database):
    db=sqlite3.connect(database.as_uri()+'?mode=ro',uri=True)
    try:
        assert db.execute('PRAGMA user_version').fetchone()==(20,)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not db.execute('PRAGMA foreign_key_check').fetchall()
        rows=db.execute('SELECT reported_total,reported_input,reported_output,reported_cached_input,pricing_json FROM ai_usage_attempts ORDER BY id').fetchall()
        assert len(rows)==3 and rows[0]==(13,None,None,None,None)
        for row,currency in zip(rows[1:],('CNY','USD')):
            assert row[:4]==(120,100,20,60)
            price=json.loads(row[4])
            assert price=={'model':'m','currency':currency,
                'inputMicroPerMillion':2000000,'outputMicroPerMillion':3000000}
        current=json.loads(db.execute('SELECT config FROM api_profiles').fetchone()[0])
        assert current['pricing']['currency']=='USD'
        assert current['pricing']['inputMicroPerMillion']==999000000
        assert db.execute('SELECT COUNT(*) FROM read_ranges').fetchone()==(0,)
        raw=json.dumps(db.execute('SELECT * FROM ai_usage_attempts').fetchall(),ensure_ascii=False)
        assert 'synthetic-only' not in raw and '合成请求，不联网' not in raw
    finally:
        db.close()
check(root/'reader.sqlite')
restored=list((root/'restored-libraries').glob('restore-*'))
assert len(restored)==1 and not (restored[0]/'secrets').exists()
check(restored[0]/'reader.sqlite')
images={}
for name in ('currency-summary.png','reported-counts.png','history-after-price-change.png'):
    data=(root/name).read_bytes()
    assert data.startswith(b'\x89PNG\r\n\x1a\n') and len(data)>1000
    images[name]=hashlib.sha256(data).hexdigest()
audit={'verified':True,'realApiRequests':0,'schema':20,
    'attempts':3,'pricedAttempts':2,'currenciesKeptSeparate':True,
    'historicalPricesUnaffectedByProfileEdit':True,'legacyUnknownFieldsPreserved':True,
    'backupIndependentlyVerified':True,'sourcePreserved':True,
    'screenshots':images,'visualReviewRecordedSeparately':True}
args.output.write_text(json.dumps(audit,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps(audit,ensure_ascii=False))
