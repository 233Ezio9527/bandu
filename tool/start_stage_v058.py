"""Prepare the next scope repair against frozen, not-yet-delivered v057 inputs."""
import hashlib
import json
import os
from pathlib import Path
import shutil

source = Path(__file__).resolve().parent.parent
target = Path('D:/codex-toolchains/authoring/bandu-build-v058-source')
assert source.name == 'bandu-build-v057-source' and not target.exists()
frozen = source / 'artifacts/source-v057-pre-full-r1.json'
manifest = json.loads(frozen.read_text(encoding='utf-8-sig'))
assert manifest['verified'] and manifest['version'] == '0.57.0+57'
for name, sha in manifest['files'].items():
    assert hashlib.sha256((source / name).read_bytes()).hexdigest() == sha, name
excluded = {'.dart_tool', 'build', 'artifacts', 'dist', '.git', '.gradle', '.cxx', '.kotlin',
            'ephemeral', '.plugin_symlinks', '__pycache__', 'generated'}
private = {'local.properties', 'key.properties', 'debug.keystore', '.flutter-plugins-dependencies'}
target.mkdir()
count = 0
for current, dirs, names in os.walk(source, followlinks=False):
    dirs[:] = [name for name in dirs if name not in excluded and not (Path(current) / name).is_symlink()]
    for name in names:
        path = Path(current) / name
        if path.is_symlink() or name in private or path.suffix in {'.jks', '.keystore', '.log'}:
            continue
        destination = target / path.relative_to(source)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)
        count += 1
pubspec = target / 'pubspec.yaml'
pubspec.write_text(pubspec.read_text(encoding='utf-8').replace('version: 0.57.0+57', 'version: 0.58.0+58'), encoding='utf-8')
for name in ['windows-task.ps1', 'build-android.ps1', 'verify-apk.ps1', 'package-prototype.ps1']:
    path = target / 'scripts' / name
    path.write_text(path.read_text(encoding='utf-8-sig').replace('workspaces-bandu-build-v057-source', 'workspaces-bandu-build-v058-source'), encoding='utf-8')
for relative in ['.dart_tool/package_config.json', '.dart_tool/package_graph.json',
    '.dart_tool/hooks_runner/shared/sqlite3/build/download-2d389501/sqlite3.dll']:
    destination = target / relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source / relative, destination)
(target / 'artifacts').mkdir()
shutil.copy2(source / 'artifacts/requirements-v1-audit-preparation.json', target / 'artifacts/requirements-v1-audit-preparation.json')
marker = dict(version='0.58.0+58', base=str(source), baseDelivered=False, baseRuntimeFreeze=str(frozen),
              baseSourceEvidenceVerified=True, copiedFiles=count, privateFilesIncluded=False,
              focus='Original-scope shelf metadata, classification and management repairs',
              delivered=False, completeV1=False, mustPropagateAnySubsequent057RuntimeFixes=True)
(target / 'artifacts/stage-v058-start.json').write_text(json.dumps(marker, indent=2), encoding='utf-8')
print(json.dumps(marker))
