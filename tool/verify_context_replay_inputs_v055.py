"""Verify unchanged sealed Release inputs before replaying the corrected monitor."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('--sealed', type=Path, required=True)
p.add_argument('--prepared', type=Path, required=True)
a = p.parse_args()
seal = json.loads(a.sealed.read_text(encoding='utf-8-sig'))
workspace, previous, prepared = map(Path.resolve, [Path(seal['workspace']), Path(seal['library']), a.prepared])
assert seal['sourceAndBinariesVerified'] and not seal['sourceOnly']
assert workspace == Path('D:/codex-toolchains/builds/bandu-build-v026-1750').resolve()
assert previous.name == 'bandu-full-v055-contexts' and prepared.name == 'bandu-full-v055-contexts-r2'
assert prepared.drive.upper() == 'D:' and not (prepared / 'report.json').exists()
marker = json.loads((prepared / 'memory-probe-input.json').read_text(encoding='utf-8'))
assert marker['synthetic'] and marker['ideaContextsOnly'] and marker['realRequests'] == 0
def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()
for name, expected in seal['files'].items():
    assert digest(workspace / name) == expected, name
    prefix = 'build/windows/x64/runner/Release/'
    old = previous / ('binaries/' + name.removeprefix(prefix) if name.startswith(prefix) else 'sources/' + name)
    assert digest(old) == expected, name
scripts = {name: digest(workspace / 'scripts' / name) for name in ['benchmark-full-app.ps1', 'process-memory.ps1']}
result = {'verified': True, 'verifiedAtUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
          'inputFiles': len(seal['files']), 'previousSealedManifest': str(a.sealed.resolve()),
          'newFixture': str(prepared), 'unchangedReleaseBinariesAndSources': True,
          'monitorScripts': scripts, 'purpose': 'Fresh fixture; same diagnostic binary; corrected strict workload recognition only'}
output = prepared / 'replay-source-binary-verification.json'
assert not output.exists()
output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
