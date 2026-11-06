"""Verify ordinary v058 packages against exact build files and native tools."""
import hashlib
import json
from pathlib import Path
import re
import struct
import zipfile

ROOT = Path(__file__).resolve().parent.parent
BUILD = Path('D:/codex-toolchains/builds/bandu-build-v058-validation-r1')
assert ROOT.name == 'bandu-build-v058-source' and BUILD.is_dir()


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def load(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


dist = BUILD / 'dist'
bundle = dist / 'bandu-prototype-0.58.0-windows-x64'
windows = dist / 'bandu-prototype-0.58.0-windows-x64.zip'
apk = dist / 'bandu-prototype-0.58.0-android-arm64-release.apk'
release = BUILD / 'build/windows/x64/runner/Release'
config = (BUILD / 'windows/flutter/ephemeral/generated_config.cmake').read_text(encoding='utf-8')
entry = re.search(r'"FLUTTER_TARGET=([^"]+)"', config).group(1).replace('\\', '/')
entry = re.sub('/+', '/', entry)
assert re.search(r'(^|/)lib/main\.dart$', entry)
metadata = load(BUILD / 'artifacts/package-v058-native-metadata.json')
assert metadata['windowsProductVersion'].startswith('0.58.0+58')
exe = release / 'bandu_reader.exe'
with exe.open('rb') as stream:
    assert stream.read(2) == b'MZ'
    stream.seek(0x3c)
    pe = struct.unpack('<I', stream.read(4))[0]
    stream.seek(pe)
    assert stream.read(4) == b'PE\0\0' and struct.unpack('<H', stream.read(2))[0] == 0x8664
assert metadata['windowsExeSha256'].lower() == digest(exe)
assert metadata['apkSha256'].lower() == digest(apk)
assert digest(apk) == digest(BUILD / 'build/app/outputs/flutter-apk/app-release.apk')

files = {}
for file in release.rglob('*'):
    if file.is_file():
        relative = file.relative_to(release).as_posix()
        assert digest(bundle / relative) == digest(file), relative
        files[relative] = digest(file)
assert 'bandu_reader.exe' in files and 'data/app.so' in files
for name in ['vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll']:
    assert (bundle / name).is_file()
members = {}
with zipfile.ZipFile(windows) as archive:
    assert archive.testzip() is None
    for item in archive.infolist():
        if item.is_dir():
            continue
        parts = item.filename.split('/')
        assert parts[0] == bundle.name and not set(parts) & {'', '.', '..'}
        assert not any(part.lower().endswith(('.secret', '.sqlite', '.bandu', '.jks', '.keystore')) for part in parts)
        relative = '/'.join(parts[1:])
        assert relative not in members
        with archive.open(item) as stream:
            sha = hashlib.file_digest(stream, 'sha256').hexdigest()
        assert sha == digest(bundle / relative), relative
        members[relative] = sha
assert set(files) <= members.keys()
assert set(members) == {path.relative_to(bundle).as_posix() for path in bundle.rglob('*') if path.is_file()}
with zipfile.ZipFile(apk) as archive:
    assert archive.testzip() is None
    names = set(archive.namelist())
    assert 'lib/arm64-v8a/libapp.so' in names
    assert not any(name.endswith('kernel_blob.bin') or '/x86/' in name or '/armeabi-v7a/' in name for name in names)
    assert not any(name.lower().endswith(('.secret', '.sqlite', '.bandu', '.jks', '.keystore')) for name in names)
prefix = BUILD / 'artifacts/apk-v058-final'
badging = prefix.with_name(prefix.name + '-badging.txt').read_text(encoding='utf-8-sig')
signature = prefix.with_name(prefix.name + '-signature.txt').read_text(encoding='utf-8-sig')
elf = load(prefix.with_name(prefix.name + '-elf.json'))
assert "versionCode='58' versionName='0.58.0'" in badging
assert "sdkVersion:'29'" in badging and "targetSdkVersion:'36'" in badging
assert "native-code: 'arm64-v8a'" in badging and 'application-debuggable' not in badging
assert 'c7d5fdef8a556175d0cfd8e12f2e570ca839be04082949842234650d96213b01' in signature
assert len(elf['libraries']) == 5 and all(item['supports16KiBElfAlignment'] for item in elf['libraries'])
result = dict(verified=True, version='0.58.0+58', ordinaryWindowsEntry=entry,
              windowsReleaseFiles=files, zipMembers=members, privateFilesIncluded=False,
              sameAndroidCertificate=True, androidArm64Release=True, elf16KiBVerified=True,
              windowsX64PeVerified=True, windowsProductVersion=metadata['windowsProductVersion'],
              packages=[dict(path=str(path), bytes=path.stat().st_size, sha256=digest(path)) for path in [windows, apk]])
output = BUILD / 'artifacts/package-v058-final-verification.json'
assert not output.exists()
output.write_text(json.dumps(result, indent=2), encoding='utf-8')
print(json.dumps({key: result[key] for key in ['verified', 'version', 'sameAndroidCertificate', 'packages']}))
