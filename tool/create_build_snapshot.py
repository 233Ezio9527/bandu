"""Create a new owned build copy; never move/delete source files or caches."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import re
import shutil

from source_manifest_inputs import source_inputs

parser = argparse.ArgumentParser()
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
source = Path(__file__).resolve().parent.parent
target = args.output.resolve()
assert target.drive.upper() == 'D:' and re.fullmatch(r'bandu-build-v[0-9]+-[a-z0-9-]+', target.name)
assert not target.exists() and not target.is_relative_to(source)
excluded = {'.git', '.dart_tool', 'build', 'ephemeral', '.plugin_symlinks', '.gradle', '.cxx', '.kotlin', '__pycache__', 'generated'}
private = {'local.properties', 'key.properties', 'debug.keystore'}
target.mkdir(parents=True, exist_ok=False)
for folder in ('lib', 'test', 'integration_test', 'test_driver', 'assets', 'third_party', 'android', 'windows', 'scripts', 'tool'):
    for path in (source / folder).rglob('*'):
        relative = path.relative_to(source)
        if path.is_symlink() or not path.is_file() or set(relative.parts) & excluded or path.name in private or path.suffix in ('.jks', '.keystore'):
            continue
        destination = target / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, destination)
for name in ('pubspec.yaml', 'pubspec.lock', 'analysis_options.yaml', '.metadata', '.gitignore', 'README.md'):
    shutil.copyfile(source / name, target / name)
# A separate, generated ASCII alias preserves the active workspace's alias.
alias_folder = 'workspaces-' + target.name
for path in (target / 'scripts').glob('*.ps1'):
    script = path.read_text(encoding='utf-8-sig'); script = re.sub(r'workspaces(?:-bandu-build-[A-Za-z0-9-]+)?', alias_folder, script)
    path.write_text(script, encoding='utf-8')
for name in ('artifacts', 'artifacts/integration', 'dist'):
    (target / name).mkdir(parents=True, exist_ok=True)
files = {}
for path in source_inputs(source):
    relative = path.relative_to(source).as_posix()
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    assert hashlib.sha256((target / relative).read_bytes()).hexdigest() == digest, relative
    files[relative] = digest
manifest = {'source': str(source), 'buildRoot': str(target), 'aliasFolder': alias_folder,
            'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'runtimeFiles': files, 'sourceFilesDeletedOrMoved': False,
            'sourceCachesAccessed': False, 'containsCredentials': False}
(target / 'build-snapshot.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'created': str(target), 'runtimeFilesVerified': len(files), 'aliasFolder': alias_folder}))
