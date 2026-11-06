"""Copy this stage into the owned reusable build tree; preserve local tool setup."""
import json
import os
from pathlib import Path
import shutil

source = Path(__file__).resolve().parent.parent
target = Path('D:/codex-toolchains/builds/bandu-build-v026-1750').resolve()
assert source.name == 'bandu-build-v054-source' and source.drive.upper() == 'D:'
assert target.name == 'bandu-build-v026-1750' and target.drive.upper() == 'D:'
delivered = json.loads((target / 'artifacts/stage-v053-delivered.json').read_text(encoding='utf-8-sig'))
assert delivered['delivered'] and not delivered['completeV1']
excluded = {'.dart_tool', 'build', 'ephemeral', '.plugin_symlinks', '.gradle', '.cxx', '.kotlin', '__pycache__', 'generated'}
private = {'local.properties', 'key.properties', 'debug.keystore'}
alias_scripts = {'windows-task.ps1', 'build-android.ps1', 'verify-apk.ps1', 'package-prototype.ps1'}
copied = 0
for folder in ['lib', 'test', 'integration_test', 'test_driver', 'assets', 'third_party', 'android', 'windows', 'scripts', 'tool', 'docs']:
    for current, dirs, names in os.walk(source / folder):
        dirs[:] = [d for d in dirs if d not in excluded and not (Path(current) / d).is_symlink()]
        for name in names:
            path = Path(current) / name
            if path.is_symlink() or name in private or path.suffix in {'.jks', '.keystore'}:
                continue
            if folder == 'scripts' and name in alias_scripts:
                continue
            destination = target / path.relative_to(source)
            assert destination.resolve().is_relative_to(target)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, destination)
            copied += 1
for name in ['pubspec.yaml', 'pubspec.lock', 'analysis_options.yaml', '.metadata', '.gitignore', 'README.md']:
    shutil.copy2(source / name, target / name)
    copied += 1
print(json.dumps({'verified': True, 'copied': copied, 'target': str(target), 'privateFilesIncluded': False, 'deletedFiles': 0}))
