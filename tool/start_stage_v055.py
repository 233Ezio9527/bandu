"""Prepare the next isolated authoring tree without starting its SDK workload."""
import json
import os
from pathlib import Path
import shutil

source = Path(__file__).resolve().parent.parent
target = Path('D:/codex-toolchains/authoring/bandu-build-v055-source').resolve()
assert source.name == 'bandu-build-v054-source' and source.drive.upper() == 'D:'
assert target.drive.upper() == 'D:' and not target.exists()
excluded = {'.dart_tool', 'build', 'artifacts', 'dist', '.git', '.gradle', '.cxx', '.kotlin', 'ephemeral', '.plugin_symlinks', '__pycache__', 'generated'}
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
assert 'version: 0.54.0+54' in text
pubspec.write_text(text.replace('version: 0.54.0+54', 'version: 0.55.0+55'), encoding='utf-8')
for name in ['windows-task.ps1', 'build-android.ps1', 'verify-apk.ps1', 'package-prototype.ps1']:
    path = target / 'scripts' / name
    path.write_text(path.read_text(encoding='utf-8-sig').replace('workspaces-bandu-build-v054-source', 'workspaces-bandu-build-v055-source'), encoding='utf-8')
config = json.loads((source / '.dart_tool/package_config.json').read_text(encoding='utf-8'))
for package in config['packages']:
    if package['name'] == 'bandu_reader':
        package['rootUri'] = '../'
(target / '.dart_tool').mkdir()
(target / '.dart_tool/package_config.json').write_text(json.dumps(config, indent=2), encoding='utf-8')
(target / 'artifacts').mkdir()
marker = {'version': '0.55.0+55', 'base': str(source), 'baseStillUnderVerification': True,
          'mustReconcileFinal054RuntimeAndReadme': True, 'sdkStarted': False,
          'mustNotUseBuildWorkspaceUntil054Delivered': True,
          'focus': ['Multiple removable original/AI idea attachments', 'Selected cross-book inspiration summaries with source links'],
          'privateFilesIncluded': False, 'copiedFiles': count}
(target / 'artifacts/stage-v055-start.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(marker))
