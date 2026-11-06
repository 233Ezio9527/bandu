"""Recheck sealed sources and binaries after the ordinary build replaces Release."""
import argparse
import hashlib
import json
from pathlib import Path
from diagnostic_provenance import (digest, relative_path, regular_path, validate_scope, write_new,
                                  verify_preserved_measurements)

parser = argparse.ArgumentParser()
parser.add_argument('manifest', type=Path)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
manifest = json.loads(args.manifest.read_text(encoding='utf-8-sig'))
assert manifest['sourceAndBinariesVerified'] and not manifest['sourceOnly']
root = regular_path(Path(manifest['library']))
marker_path = validate_scope(manifest['entry'], Path(manifest['library']))
if 'markerSha256' in manifest:
    assert digest(marker_path) == manifest['markerSha256'], 'Diagnostic marker changed'
runtime_prefix = 'build/windows/x64/runner/Release/'
for relative, expected in manifest['files'].items():
    relative_path(relative)
    file = regular_path(root / 'binaries' / relative[len(runtime_prefix):] if relative.startswith(runtime_prefix)
                        else root / 'sources' / relative)
    assert file.is_relative_to(root)
    with file.open('rb') as stream:
        assert hashlib.file_digest(stream, 'sha256').hexdigest() == expected, relative
result = {'verified': True, 'files': len(manifest['files']), 'root': str(root),
          'checkedPreservedFilesAfterNormalBuild': True,
          **verify_preserved_measurements(manifest, root)}
assert not args.output.exists()
write_new(args.output, result)
print(json.dumps(result))
