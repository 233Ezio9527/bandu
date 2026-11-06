"""Keep native UI proof tied to unchanged application code after probe-only edits."""
import argparse
import json
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('--native', type=Path, required=True)
p.add_argument('--memory', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
native = json.loads(a.native.read_text(encoding='utf-8-sig'))
memory = json.loads(a.memory.read_text(encoding='utf-8-sig'))
assert native['sourceOnly'] and native['verified'] and memory['sourceOnly']
assert native['version'] == '0.55.0+55'
assert native['files'].keys() == memory['files'].keys()
changed = sorted(name for name, digest in native['files'].items() if memory['files'][name] != digest)
allowed = 'lib/diagnostics/idea_context_probe.dart'
assert set(changed) <= {allowed}, changed
source = Path(memory['referenceSource']).resolve()
assert source.drive.upper() == 'D:' and source.name == 'bandu-build-v055-source'
references = [path.relative_to(source).as_posix() for path in (source / 'lib').rglob('*.dart')
              if 'idea_context_probe.dart' in path.read_text(encoding='utf-8')]
assert references == ['lib/full_app_diagnostics_main.dart'], references
target = (source / 'integration_test/idea_context_reader_test.dart').read_text(encoding='utf-8')
assert 'package:bandu_reader/main.dart' in target and 'full_app_diagnostics_main.dart' not in target
result = {'verified': True, 'nativeManifest': str(a.native.resolve()),
          'memoryManifest': str(a.memory.resolve()), 'changedDiagnosticFiles': changed,
          'unchangedFrozenFiles': len(native['files']) - len(changed),
          'normalApplicationCodeUnchanged': True,
          'diagnosticImporters': references,
          'meaning': 'Retain the native UI workflow evidence; the changed probe is separately compiled, sampled and sealed. This is not a claim of identical whole-source manifests.'}
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
