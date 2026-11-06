"""Independent, streaming 20M-unit codec fixtures; use a fresh explicit output."""
import argparse
import hashlib
import json
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--output', required=True)
parser.add_argument('--utf8-source', required=True)
args = parser.parse_args()
root = Path(args.output).resolve()
root.mkdir(parents=True, exist_ok=False)
records = []
target = root / 'utf16le-20m.txt'
units, digest = 0, hashlib.sha256()
with Path(args.utf8_source).open('r', encoding='utf-8-sig', newline='') as source, target.open('xb') as output:
    output.write(b'\xff\xfe')
    while chunk := source.read(65536):
        encoded = chunk.encode('utf-16-le')
        units += len(encoded) // 2
        digest.update(encoded)
        output.write(encoded)
assert units == 20_000_000
records.append({'file': str(target), 'encoding': 'utf16le', 'units': units, 'canonicalUtf16leSha256': digest.hexdigest()})
target = root / 'gbk-20m.txt'
units, digest = 0, hashlib.sha256()
line = '第一章 雨中的地图\n林舟说：“明天再走。”\nChapter 1; English 123; 结束。\n\n'
batch = line * 1000
with target.open('xb') as output:
    while units < 20_000_000:
        chunk = batch[:20_000_000-units]
        units += len(chunk)
        digest.update(chunk.encode('utf-16-le'))
        output.write(chunk.encode('gbk'))
records.append({'file': str(target), 'encoding': 'gbk', 'units': units, 'canonicalUtf16leSha256': digest.hexdigest()})
(root / 'expected.json').write_text(json.dumps(records, indent=2), encoding='utf-8')
print(json.dumps(records))
