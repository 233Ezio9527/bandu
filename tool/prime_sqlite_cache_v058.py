"""Prime owned build-hook caches with package-pinned, SHA-verified SQLite assets."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


parser = argparse.ArgumentParser()
parser.add_argument('--workspace', type=Path, required=True)
args = parser.parse_args()
workspace = args.workspace.resolve()
assert workspace.parent == Path('D:/codex-toolchains/builds').resolve()
assert workspace.name.startswith('bandu-build-v058-')
assert workspace == args.workspace.absolute()
for parent in [workspace, *workspace.parents]:
    assert not parent.is_symlink() and not parent.is_junction()
hashes = Path('D:/codex-toolchains/pub-cache/hosted/pub.dev/sqlite3-3.7.1/lib/src/hook/asset_hashes.dart')
text = hashes.read_text(encoding='utf-8')
assert "releaseTag = 'sqlite3-3.7.1'" in text
assets = []
for asset, name, source_root in [
    ('sqlite3.x64.windows.dll', 'sqlite3.dll', Path('D:/codex-toolchains/builds/bandu-build-v058-validation-r1')),
    ('libsqlite3.arm64.android.so', 'libsqlite3.so', Path('D:/codex-toolchains/builds/bandu-build-v057-validation-r1')),
]:
    expected, = re.findall("'" + re.escape(asset) + "': '([a-f0-9]{64})'", text)
    relative = Path('.dart_tool/hooks_runner/shared/sqlite3/build') / ('download-' + expected[:8]) / name
    source = source_root / relative
    assert digest(source) == expected, source
    target = workspace / relative
    for parent in [target.parent, *target.parent.parents]:
        assert not parent.is_symlink() and not parent.is_junction()
    target.parent.mkdir(parents=True, exist_ok=True)
    existed = target.exists()
    if existed:
        assert digest(target) == expected, 'Do not replace a different cached binary'
    else:
        shutil.copyfile(source, target)
    assert digest(target) == expected
    assets.append(dict(asset=asset, sha256=expected, source=str(source),
                       target=str(target), bytes=target.stat().st_size, alreadyPresent=existed))
output = workspace / 'artifacts/sqlite-cache-v058-prime-r1.json'
with output.open('x', encoding='utf-8') as stream:
    json.dump(dict(verified=True, package='sqlite3-3.7.1', hashAuthority=str(hashes),
                   hashAuthoritySha256=digest(hashes), assets=assets,
                   sdkOrPackageSourceModified=False, postBuildPackageInjection=False), stream, indent=2)
print(json.dumps(dict(verified=True, cachedAssets=len(assets), evidence=str(output))))
