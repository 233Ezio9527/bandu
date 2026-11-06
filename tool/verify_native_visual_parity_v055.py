"""Reuse visual review only for four exactly identical native screenshots."""
import argparse
import hashlib
import json
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('--audit', type=Path, required=True)
p.add_argument('--previous-review', type=Path, required=True)
p.add_argument('--source-manifest', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
audit = json.loads(a.audit.read_text(encoding='utf-8-sig'))
previous = json.loads(a.previous_review.read_text(encoding='utf-8-sig'))
source = json.loads(a.source_manifest.read_text(encoding='utf-8-sig'))
assert audit['verified'] and previous['verified'] and source['verified']
assert source['version'] == '0.55.0+55' and audit['realApiRequests'] == 0
assert len(audit['screenshots']) == 4 and audit['screenshots'] == previous['screenshots'], 'Changed images require a new visual inspection'
root = Path(audit['root']).resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('idea-context-v055-')
for name, digest in audit['screenshots'].items():
    assert Path(name).name == name and hashlib.sha256((root / name).read_bytes()).hexdigest() == digest
result = {'verified': True, 'root': str(root), 'sourceManifest': a.source_manifest.name,
          'screenshots': audit['screenshots'], 'allFourByteIdenticalToVisuallyReviewed': True,
          'earlierReview': str(a.previous_review.resolve()), 'physicalAndroidTested': False}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'byteIdenticalImages': 4}))
