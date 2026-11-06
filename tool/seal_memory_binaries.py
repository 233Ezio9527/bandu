"""Verify a frozen diagnostic source manifest and preserve its measured binaries."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
from diagnostic_provenance import (relative_path, regular_path, validate_scope, verify_target, write_new,
                                  measurement_sources, verify_preserved_measurements)
from source_manifest_inputs import source_inputs


def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        while chunk := stream.read(1024 * 1024):
            result.update(chunk)
    return result.hexdigest()


parser = argparse.ArgumentParser()
parser.add_argument('--sources', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
workspace = Path(__file__).resolve().parent.parent
manifest = json.loads(args.sources.read_text(encoding='utf-8-sig'))
assert manifest['sourceOnly']
root = regular_path(Path(manifest['library']))
marker_path = validate_scope(manifest['entry'], Path(manifest['library']))
if 'markerSha256' in manifest:
    assert digest(marker_path) == manifest['markerSha256'], 'Diagnostic marker changed'
assert Path(manifest['workspace']).resolve() == workspace
assert not args.output.exists(), 'Never overwrite binary evidence'
assert not (root / 'binaries').exists(), 'Never overwrite preserved measured binaries'
assert not (root / 'sources').exists(), 'Never overwrite preserved measured sources'
assert not (root / 'measurement-sources').exists()
assert not (root / 'measurement-inputs').exists()
if 'measurementFiles' in manifest:
    assert measurement_sources(workspace) == manifest['measurementFiles'], 'Measurement tools changed since freeze'
    assert measurement_sources(Path(manifest['referenceSource'])) == manifest['referenceMeasurementFiles'], 'Reference measurement tools changed'
assert set(manifest['files']) == {
    path.relative_to(workspace).as_posix() for path in source_inputs(workspace)
}, 'Frozen diagnostic source inventory changed'
for name, expected in manifest['files'].items():
    relative_path(name)
    source = regular_path(workspace / name)
    assert source.is_relative_to(workspace) and digest(source) == expected, name
config = (workspace / 'windows/flutter/ephemeral/generated_config.cmake').read_text(encoding='utf-8')
verify_target(config, manifest['entry'], workspace)
files = dict(manifest['files'])
release = workspace / 'build/windows/x64/runner/Release'
measured = [(path, path.relative_to(release).as_posix())
            for path in sorted(release.rglob('*')) if path.is_file()]
assert any(name == 'bandu_reader.exe' for _, name in measured)
assert any(name == 'data/app.so' for _, name in measured)
for source, _ in measured:
    regular_path(source)
    assert source.is_file()
for name, expected in manifest['files'].items():
    target = root / 'sources' / name
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(workspace / name, target)
    assert digest(target) == expected, name
preserved = root / 'binaries'
preserved.mkdir()
for source, name in measured:
    target = preserved / name
    target.parent.mkdir(parents=True, exist_ok=True)
    expected = digest(source)
    shutil.copyfile(source, target)
    assert digest(target) == expected
    files[source.relative_to(workspace).as_posix()] = expected
for name, expected in manifest.get('measurementFiles', {}).items():
    relative_path(name)
    target = root / 'measurement-sources' / name
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(workspace / name, target)
    assert digest(target) == expected, name
for item in manifest.get('measurementInputs', []):
    relative_path(item['preserved'])
    source = regular_path(Path(item['path']))
    assert digest(source) == item['sha256'], 'Immutable measurement input changed'
    target = root / item['preserved']
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)
    assert digest(target) == item['sha256'], item['preserved']
result = dict(manifest, sourceOnly=False, files=files, sourceAndBinariesVerified=True,
              measurementInputsVerified='measurementFiles' in manifest)
verify_preserved_measurements(result, root)
write_new(args.output, result)
print(json.dumps({'verified': True, 'files': len(files), 'preserved': str(preserved)}))
