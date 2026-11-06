"""Prepare maintenance work only from the delivered and preserved 0.55 stage."""
import hashlib
import json
import os
from pathlib import Path
import shutil

source = Path(__file__).resolve().parent.parent
build = Path('D:/codex-toolchains/builds/bandu-build-v026-1750')
target = Path('D:/codex-toolchains/authoring/bandu-build-v056-source').resolve()
assert source.name == 'bandu-build-v055-source' and source.drive.upper() == 'D:'
delivery = json.loads((source / 'artifacts/stage-v055-delivered.json').read_text(encoding='utf-8-sig'))
assert delivery['delivered'] and not delivery['completeV1'] and delivery['version'] == '0.55.0+55'
assert target.drive.upper() == 'D:' and not target.exists()
evidence = json.loads(Path(delivery['sourceEvidence']).read_text(encoding='utf-8-sig'))
assert evidence['verified'] and not evidence['privateFilesIncluded']
for name, digest in evidence['files'].items():
    assert hashlib.sha256((source / name).read_bytes()).hexdigest() == digest, name
sqlite_seed = Path('.dart_tool/hooks_runner/shared/sqlite3/build/download-2d389501/sqlite3.dll')
assert hashlib.sha256((source / sqlite_seed).read_bytes()).hexdigest() == '2d3895016698b9263128b8252ba28ad4c6785d4c0f12bb92827c250835f00d0d'
excluded = {'.dart_tool', 'build', 'artifacts', 'dist', '.git', '.gradle', '.cxx', '.kotlin',
            'ephemeral', '.plugin_symlinks', '__pycache__', 'generated'}
private = {'local.properties', 'key.properties', 'debug.keystore'}
target.mkdir()
count = 0
for current, dirs, names in os.walk(source):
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
text = pubspec.read_text(encoding='utf-8')
assert 'version: 0.55.0+55' in text
pubspec.write_text(text.replace('version: 0.55.0+55', 'version: 0.56.0+56'), encoding='utf-8')
for name in ['windows-task.ps1', 'build-android.ps1', 'verify-apk.ps1', 'package-prototype.ps1']:
    path = target / 'scripts' / name
    path.write_text(path.read_text(encoding='utf-8-sig').replace('workspaces-bandu-build-v055-source', 'workspaces-bandu-build-v056-source'), encoding='utf-8')
config = json.loads((source / '.dart_tool/package_config.json').read_text(encoding='utf-8'))
for package in config['packages']:
    if package['name'] == 'bandu_reader':
        package['rootUri'] = '../'
(target / '.dart_tool').mkdir()
(target / '.dart_tool/package_config.json').write_text(json.dumps(config, indent=2), encoding='utf-8')
(target / sqlite_seed).parent.mkdir(parents=True, exist_ok=True)
shutil.copy2(source / sqlite_seed, target / sqlite_seed)
(target / 'artifacts').mkdir()
for name in ['next-stage-maintenance-audit.json', 'maintenance-schema-v056-confirmed-fields.json', 'maintenance-notes-v056.json']:
    shutil.copy2(source / 'artifacts' / name, target / 'artifacts' / name)
marker = {'version': '0.56.0+56', 'base': str(source), 'baseDelivered': True,
          'baseSourceEvidenceVerified': True, 'sdkStarted': False,
          'focus': ['Selective AI-result cleanup with reference preview', 'Old immutable source cleanup with explicit unavailability and portable backup'],
          'privateFilesIncluded': False, 'copiedFiles': count}
(target / 'artifacts/stage-v056-start.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(marker))
