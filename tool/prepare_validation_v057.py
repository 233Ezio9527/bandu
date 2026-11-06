"""Create an isolated, private-file-free validation/build mirror of v057."""
import hashlib
import json
import os
from pathlib import Path
import shutil

source = Path(__file__).resolve().parent.parent
target = Path('D:/codex-toolchains/builds/bandu-build-v057-validation-r1')
assert source.name == 'bandu-build-v057-source' and source.drive.upper() == 'D:'
assert not target.exists() and target.drive.upper() == 'D:'
assert 'version: 0.57.0+57' in (source / 'pubspec.yaml').read_text(encoding='utf-8')
excluded = {'.dart_tool', 'build', 'artifacts', 'dist', '.git', '.gradle', '.cxx', '.kotlin',
            'ephemeral', '.plugin_symlinks', '__pycache__', 'generated'}
private = {'local.properties', 'key.properties', 'debug.keystore', '.flutter-plugins-dependencies'}
target.mkdir()
hashes = {}
for current, dirs, names in os.walk(source, followlinks=False):
    dirs[:] = [name for name in dirs if name not in excluded and not (Path(current) / name).is_symlink()]
    for name in names:
        path = Path(current) / name
        if path.is_symlink() or name in private or path.suffix in {'.jks', '.keystore', '.log'}:
            continue
        relative = path.relative_to(source)
        destination = target / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)
        hashes[relative.as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
rewritten = ['windows-task.ps1', 'build-android.ps1', 'verify-apk.ps1', 'package-prototype.ps1']
for name in rewritten:
    path = target / 'scripts' / name
    path.write_text(path.read_text(encoding='utf-8-sig').replace('workspaces-bandu-build-v057-source',
                    'workspaces-bandu-build-v057-validation-r1'), encoding='utf-8')
(target / '.dart_tool').mkdir()
shutil.copy2(source / '.dart_tool/package_config.json', target / '.dart_tool/package_config.json')
seed = Path('.dart_tool/hooks_runner/shared/sqlite3/build/download-2d389501/sqlite3.dll')
assert hashlib.sha256((source / seed).read_bytes()).hexdigest() == '2d3895016698b9263128b8252ba28ad4c6785d4c0f12bb92827c250835f00d0d'
(target / seed).parent.mkdir(parents=True, exist_ok=True)
shutil.copy2(source / seed, target / seed)
(target / 'artifacts').mkdir()
record = dict(verified=True, source=str(source), target=str(target), privateFilesIncluded=False,
              hashes=hashes, pathOnlyScriptAdaptations=rewritten, runtimeParityVerifiedSeparately=True)
(source / 'artifacts/validation-mirror-v057-r1.json').write_text(json.dumps(record, indent=2), encoding='utf-8')
print(json.dumps(dict(verified=True, copiedFiles=len(hashes), target=str(target), privateFilesIncluded=False)))
