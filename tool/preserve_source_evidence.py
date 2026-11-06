"""Preserve an immutable, credential-free source tree before the next stage."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil

parser = argparse.ArgumentParser()
parser.add_argument('--workspace', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--runtime-manifest', type=Path, required=True)
args = parser.parse_args()
root, output = args.workspace.resolve(), args.output.resolve()
assert root.drive.upper() == 'D:' and output.is_relative_to(root / 'artifacts')
assert output.name.startswith('source-evidence-v') and not output.exists()
frozen = json.loads(args.runtime_manifest.read_text(encoding='utf-8-sig'))['files']
excluded = {'.dart_tool', 'build', 'ephemeral', '.plugin_symlinks', '.gradle', '.cxx', '.kotlin', '__pycache__', 'generated'}
private = {'local.properties', 'key.properties', 'debug.keystore'}
files = {}
paths = []
for folder in ('lib', 'test', 'integration_test', 'test_driver', 'assets', 'third_party', 'android', 'windows', 'scripts', 'tool', 'docs'):
    paths.extend((root / folder).rglob('*'))
paths.extend(root / name for name in ('pubspec.yaml', 'pubspec.lock', 'analysis_options.yaml', '.metadata', '.gitignore', 'README.md'))
for path in sorted(paths):
    relative = path.relative_to(root)
    if not path.is_file() or path.is_symlink() or set(relative.parts) & excluded or path.name in private or path.suffix in ('.jks', '.keystore'):
        continue
    data = path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    name = relative.as_posix()
    if name in frozen:
        assert digest == frozen[name], name
    destination = output / relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(path, destination)
    assert hashlib.sha256(destination.read_bytes()).hexdigest() == digest
    files[name] = digest
assert set(frozen) <= files.keys()
manifest = {'verified': True, 'workspace': str(root), 'output': str(output),
            'runtimeManifest': str(args.runtime_manifest.resolve()),
            'frozenRuntimeFiles': len(frozen), 'files': files, 'privateFilesIncluded': False}
(output / 'source-manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'files': len(files), 'runtimeFiles': len(frozen), 'output': str(output)}))
