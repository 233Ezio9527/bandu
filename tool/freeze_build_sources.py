"""Record build-source parity without claiming a new performance measurement."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import re
from source_manifest_inputs import source_inputs

parser=argparse.ArgumentParser()
parser.add_argument('--workspace',type=Path,required=True)
parser.add_argument('--reference-source',type=Path,required=True)
parser.add_argument('--output',type=Path,required=True)
args=parser.parse_args()
root=args.workspace.resolve();reference=args.reference_source.resolve();output=args.output.resolve()
assert root.drive.upper()==reference.drive.upper()=='D:'
assert root.name.startswith('bandu-build-') and reference.name.startswith('bandu-build-')
assert output.is_relative_to(reference/'artifacts') and not output.exists()

def digest(path):
    result=hashlib.sha256()
    with path.open('rb') as stream:
        while chunk:=stream.read(1048576):result.update(chunk)
    return result.hexdigest()

files=source_inputs(root)
assert {p.relative_to(root) for p in files} == {
    p.relative_to(reference) for p in source_inputs(reference)
}, 'Build and authoring input inventories differ'
hashes={}
for path in sorted(files):
    relative=path.relative_to(root).as_posix()
    assert not path.is_symlink() and path.resolve().is_relative_to(root)
    actual=digest(path)
    assert digest(reference/relative)==actual,relative
    hashes[relative]=actual
version=re.search(r'^version: (.+)$',(root/'pubspec.yaml').read_text(encoding='utf-8'),re.M).group(1)
result={'verified':True,'purpose':'Source provenance only; no new memory or binary measurement is claimed',
    'entry':'lib/main.dart','sourceOnly':True,'version':version,'workspace':str(root),
    'referenceSource':str(reference),'frozenAtUtc':datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'files':hashes}
output.write_text(json.dumps(result,ensure_ascii=False,indent=2),encoding='utf-8')
print(json.dumps({'verified':True,'version':version,'files':len(hashes),'output':str(output)}))
