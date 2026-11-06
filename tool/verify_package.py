"""Verify current staged packages against build outputs and reject private data."""
import argparse
import hashlib
import json
import re
import zipfile
import zlib
import gzip
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--diagnostic-manifest', required=True)
parser.add_argument('--output', required=True)
parser.add_argument('--android-mode', choices=['debug', 'release'], default='debug')
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
version, build = re.search(r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$', (root / 'pubspec.yaml').read_text(encoding='utf-8'), re.M).groups()
release = root / 'build/windows/x64/runner/Release'
readme = (root / 'README.md').read_bytes()
assert not any(c < 32 and c not in (9, 10, 13) for c in readme), 'Control character in README'
configuration = (root / 'windows/flutter/ephemeral/generated_config.cmake').read_text(encoding='utf-8')
target = re.search(r'"FLUTTER_TARGET=([^"]+)"', configuration).group(1).replace('\\', '/')
target = re.sub('/+', '/', target)
assert target == 'lib/main.dart' or target.endswith('/lib/main.dart'), target
diagnostic = json.loads(Path(args.diagnostic_manifest).read_text(encoding='utf-8-sig'))
diagnostic_hash = (next(v['sha256'] for v in diagnostic['hashes'] if v['path'].endswith('/data/app.so'))
                   if 'hashes' in diagnostic else next(value for name, value in diagnostic['files'].items() if name.endswith('/data/app.so')))

def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        while data := stream.read(1024 * 1024): h.update(data)
    return h.hexdigest()

def entry_digest(archive, name):
    h = hashlib.sha256()
    with archive.open(name) as stream:
        while data := stream.read(1024 * 1024): h.update(data)
    return h.hexdigest()

assert digest(release / 'data/app.so') != diagnostic_hash, 'Diagnostic entry must never be shipped'
windows = root / f'dist/bandu-prototype-{version}-windows-x64.zip'
apk = root / f'dist/bandu-prototype-{version}-android-arm64-{args.android_mode}.apk'
secret = re.compile(rb'\bsk-[A-Za-z0-9_-]{20,}')
files = []
for path in [windows, apk]:
    with zipfile.ZipFile(path) as archive:
        assert not archive.testzip(), path.name
        names = archive.namelist()
        for name in names:
            parts = name.replace('\\', '/').split('/')
            assert all(p not in ('.', '..') for p in parts), name
            assert not set(parts) & {'secrets', 'originals', 'test', 'integration_test', 'benchmarks'}, name
            assert not name.endswith(('.sqlite', '.sqlite3', '.db', '.bandu')), name
            overlap = b''
            with archive.open(name) as stream:
                while data := stream.read(1024 * 1024):
                    assert not secret.search(overlap + data), f'Credential-like token in {name}'
                    overlap = data[-256:]
        if path == windows:
            prefix = f'bandu-prototype-{version}-windows-x64/'
            asset_prefix = prefix + 'data/flutter_assets/'
            for file in ['bandu_reader.exe', 'data/app.so', 'pdfium.dll', 'sqlite3.dll', 'flutter_windows.dll']:
                assert entry_digest(archive, prefix + file) == digest(release / file), file
            native = json.loads(archive.read(prefix + 'data/flutter_assets/NativeAssetsManifest.json'))
            mappings = native['native-assets']['windows_x64']
            for asset in ['package:pdfium_dart/libpdfium', 'package:sqlite3/src/ffi/libsqlite3.g.dart']:
                mode, library = mappings[asset]
                assert mode == 'absolute' and '/' not in library and '\\' not in library
                assert archive.getinfo(prefix + library).file_size > 0
            assert archive.read(prefix + 'README.md') == (root / 'README.md').read_bytes()
            assert archive.read(prefix + '伴读-备用显示.cmd') == (root / 'scripts/bandu-alternate-display.cmd').read_bytes()
            compressed = archive.read(prefix + 'data/flutter_assets/NOTICES.Z')
            notices = gzip.decompress(compressed) if compressed.startswith(b'\x1f\x8b') else zlib.decompress(compressed)
            assert b'enough_convert' in notices and b'Mozilla Public License' in notices
            if '  cryptography:' in (root / 'pubspec.yaml').read_text(encoding='utf-8'):
                expected_license = Path('D:/codex-toolchains/pub-cache/hosted/pub.dev/cryptography-2.9.0/LICENSE').read_text(encoding='utf-8').strip().encode('utf-8')
                assert b'\ncryptography\n' in notices and expected_license in notices, 'Missing cryptography attribution or Apache-2.0 license'
        else:
            assert digest(path) == digest(root / f'build/app/outputs/flutter-apk/app-{args.android_mode}.apk')
            asset_prefix = 'assets/flutter_assets/'
            for name in ['AssetManifest.bin', 'FontManifest.json', 'NativeAssetsManifest.json', 'NOTICES.Z', 'fonts/MaterialIcons-Regular.otf']:
                assert archive.getinfo(asset_prefix + name).file_size > 0, name
            native = json.loads(archive.read(asset_prefix + 'NativeAssetsManifest.json'))
            mappings = native['native-assets']['android_arm64']
            for asset in ['package:pdfium_dart/libpdfium', 'package:sqlite3/src/ffi/libsqlite3.g.dart']:
                mode, library = mappings[asset]
                assert mode == 'absolute' and '/' not in library and '\\' not in library
                assert archive.getinfo('lib/arm64-v8a/' + library).file_size > 0
            for family in json.loads(archive.read(asset_prefix + 'FontManifest.json')):
                for font in family['fonts']:
                    assert archive.getinfo(asset_prefix + font['asset']).file_size > 0
            compressed = archive.read(asset_prefix + 'NOTICES.Z')
            notices = gzip.decompress(compressed) if compressed.startswith(b'\x1f\x8b') else zlib.decompress(compressed)
            assert b'enough_convert' in notices and b'Mozilla Public License' in notices
            if '  cryptography:' in (root / 'pubspec.yaml').read_text(encoding='utf-8'):
                expected_license = Path('D:/codex-toolchains/pub-cache/hosted/pub.dev/cryptography-2.9.0/LICENSE').read_text(encoding='utf-8').strip().encode('utf-8')
                assert b'\ncryptography\n' in notices and expected_license in notices, 'Missing cryptography attribution or Apache-2.0 license'
            if args.android_mode == 'release':
                assert 'lib/arm64-v8a/libapp.so' in names
                assert not any(n.endswith('/kernel_blob.bin') for n in names), 'JIT kernel must not ship in Release'
        for asset in ('assets/fonts/BanduReportSC-Regular.ttf',
                      'assets/fonts/OFL-NotoSansSC.txt', 'assets/fonts/REPORT-FONT.json'):
            assert entry_digest(archive, asset_prefix + asset) == digest(root / asset), asset
    files.append({'file': path.name, 'bytes': path.stat().st_size, 'sha256': digest(path), 'noPrivateFilesOrKeyPatterns': True})
report = {'verified': True, 'version': version, 'build': int(build), 'windowsEntry': 'lib/main.dart', 'androidMode': args.android_mode,
          'currentBuildMatches': True, 'diagnosticEntryExcluded': True,
          'androidFlutterAssetsAndNativeMappingsVerified': True,
          'windowsBundledNativeMappingsVerified': True,
          'alternateDisplayLauncherVerified': True, 'enoughConvertLicenseIncluded': True,
          'cryptographyLicenseIncluded': '  cryptography:' in (root / 'pubspec.yaml').read_text(encoding='utf-8'),
          'reportFontAssetsAndLicenseMatchSource': True, 'files': files}
Path(args.output).write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(report, ensure_ascii=False))
