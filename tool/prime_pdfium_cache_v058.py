"""Reuse exact sealed057 PDFium assets in an owned058 build-hook cache.

No SDK/package source is modified and no package is patched after building.
The pinned official hook consumes this normal per-project download cache.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import zipfile


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


parser = argparse.ArgumentParser()
parser.add_argument('--workspace', type=Path, required=True)
args = parser.parse_args()
workspace = args.workspace.resolve()
assert workspace.parent == Path('D:/codex-toolchains/builds').resolve()
assert workspace.name.startswith('bandu-build-v058-')
assert workspace == args.workspace.absolute(), 'Use the canonical owned build path'
for ancestor in [workspace, *workspace.parents]:
    assert not ancestor.is_symlink() and not ancestor.is_junction()
old = Path('D:/codex-toolchains/builds/bandu-build-v057-validation-r1')
packages = [
    (old / 'dist/bandu-prototype-0.57.0-windows-x64.zip',
     '2e72825813038d740cc017189292acfea70bc6d44760fa9e30c632b7102674f3',
     'win-x64', 'pdfium.dll'),
    (old / 'dist/bandu-prototype-0.57.0-android-arm64-release.apk',
     '8363bf74bb640a68198e3b8b2a265e9c809aedc7f08e902d749a9f9eeaf41544',
     'android-arm64', 'libpdfium.so'),
]
hook = Path('D:/codex-toolchains/pub-cache/hosted/pub.dev/pdfium_dart-0.3.1/hook/build.dart')
assert "const _pdfiumRelease = 'chromium%2F7811'" in hook.read_text(encoding='utf-8')
lock = (workspace / 'pubspec.lock').read_text(encoding='utf-8')
assert 'pdfium_dart:' in lock and 'version: "0.3.1"' in lock
cache = Path('.dart_tool/hooks_runner/shared/pdfium_dart/build/chromium_7811')
entries = []
for package, package_sha, platform, name in packages:
    assert digest(package) == package_sha, package
    source = old / cache / platform / name
    assert source.is_file() and not source.is_symlink()
    with zipfile.ZipFile(package) as archive:
        candidates = [item for item in archive.infolist()
                      if Path(item.filename).name == name]
        assert len(candidates) == 1
        with archive.open(candidates[0]) as stream:
            package_member_sha = hashlib.file_digest(stream, 'sha256').hexdigest()
    assert digest(source) == package_member_sha
    if platform == 'win-x64':
        assert package_member_sha == '019b6ee6e54e5508002e43c5199b00f6caca26d32dd23c7bb229ff6855cd5394'
    target = workspace / cache / platform / name
    for parent in [target.parent, *target.parent.parents]:
        assert not parent.is_symlink() and not parent.is_junction()
    target.parent.mkdir(parents=True, exist_ok=True)
    existed = target.exists()
    if existed:
        assert digest(target) == package_member_sha, 'Never replace a different cached binary'
    else:
        shutil.copyfile(source, target)
    assert digest(target) == package_member_sha
    entries.append(dict(source=str(source), target=str(target),
                        sha256=package_member_sha, bytes=target.stat().st_size,
                        package=str(package), packageSha256=package_sha,
                        alreadyPresent=existed))
record = dict(verified=True, hook=str(hook), hookSha256=digest(hook),
              release='chromium/7811', workspace=str(workspace),
              assets=entries, sdkOrPackageSourceModified=False,
              postBuildPackageInjection=False)
output = workspace / 'artifacts/pdfium-cache-v058-prime-r1.json'
with output.open('x', encoding='utf-8') as stream:
    json.dump(record, stream, ensure_ascii=False, indent=2)
print(json.dumps(dict(verified=True, cachedAssets=len(entries), evidence=str(output))))
