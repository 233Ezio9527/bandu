"""Stream every stored source block and compare independent Python codec hashes."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('--expected', required=True)
args = parser.parse_args()
artifacts = Path(__file__).resolve().parent.parent / 'artifacts'
results = []
for expected in json.loads(Path(args.expected).read_text(encoding='utf-8')):
    encoding = expected['encoding']
    assert encoding in ('utf16le', 'gbk')
    measurement = json.loads((artifacts / f'codec-{encoding}-v017.json').read_text(encoding='utf-8-sig'))
    stderr = (artifacts / f'codec-{encoding}-v017.stderr').read_text(encoding='utf-8-sig')
    roots = re.findall(r'^Benchmark database: (.+)$', stderr, flags=re.MULTILINE)
    assert len(roots) == 1
    database = Path(roots[0].strip()) / 'reader.sqlite'
    digest = hashlib.sha256()
    position, count = 0, 0
    with sqlite3.connect(database.as_uri() + '?mode=ro', uri=True) as db:
        assert db.execute('pragma integrity_check').fetchone() == ('ok',)
        assert not list(db.execute('pragma foreign_key_check'))
        book = db.execute('select id,units,blocks,state from books').fetchone()
        assert book[3] == 'ready'
        for ordinal, start, body in db.execute('select ordinal,start,body from blocks where book_id=? order by ordinal', (book[0],)):
            encoded = body.encode('utf-16-le')
            assert ordinal == count and start == position
            count += 1
            position += len(encoded) // 2
            digest.update(encoded)
    assert position == expected['units'] == measurement['utf16Units'] == book[1]
    assert count == measurement['blocks'] == book[2]
    assert digest.hexdigest() == expected['canonicalUtf16leSha256']
    assert measurement['windowQueries'] == 90 and measurement['maxWindowUnits'] <= 32768
    results.append({'encoding': encoding, 'verified': True, 'units': position,
                    'blocks': count, 'canonicalUtf16leSha256': digest.hexdigest(),
                    'database': str(database)})
(artifacts / 'codecs-v017-independent.json').write_text(json.dumps(results, indent=2), encoding='utf-8')
print(json.dumps(results))
