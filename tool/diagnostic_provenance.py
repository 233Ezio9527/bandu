"""Allowlisted diagnostic entry/marker ownership, shared by evidence tools."""
import hashlib
import json
from pathlib import Path, PurePosixPath
import re

ENTRIES = {
    'lib/full_app_diagnostics_main.dart': ('memory-probe-input.json', 'bandu-full-'),
    'lib/pdf_diagnostics_main.dart': ('pdf-probe-input.json', 'pdf-v058-'),
    'lib/comic_diagnostics_main.dart': ('comic-probe-input.json', 'comics-v058-'),
}


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def regular_path(path):
    """Never follow a linked/junction input or output ancestor."""
    for item in [path, *path.parents]:
        assert not item.is_symlink() and not (
            hasattr(item, 'is_junction') and item.is_junction()
        ), f'Linked diagnostic path: {item}'
    return path.resolve()


def validate_scope(entry, library):
    assert entry in ENTRIES, f'Unsupported diagnostic entry: {entry}'
    root = regular_path(library)
    marker_name, prefix = ENTRIES[entry]
    assert root.name.startswith(prefix), (entry, root)
    marker_path = regular_path(root / marker_name)
    marker = json.loads(marker_path.read_text(encoding='utf-8-sig'))
    assert marker['synthetic'] is True and marker['realRequests'] == 0
    if entry != 'lib/full_app_diagnostics_main.dart':
        assert marker['cycles'] == 30 and len(marker['books']) == 2
        assert marker.get('entry', entry) == entry
        assert marker['alternateModes'] is True
    return marker_path


def relative_path(name):
    assert isinstance(name, str) and '\\' not in name and ':' not in name, name
    value = PurePosixPath(name)
    assert value.parts and not value.is_absolute() and '..' not in value.parts
    assert str(value) == name and name not in {'.', ''}, name
    return value


def verify_target(config, entry, workspace):
    targets = re.findall(r'FLUTTER_TARGET=([^"\r\n]+)', config)
    assert len(targets) == 1, 'Exactly one Flutter build target must be recorded'
    normalized = re.sub('/+', '/', targets[0].replace('\\', '/'))
    assert normalized.casefold() in {
        entry.casefold(), (workspace / entry).as_posix().casefold()
    }, (normalized, entry)


def write_new(path, value):
    with path.open('x', encoding='utf-8') as stream:
        json.dump(value, stream, ensure_ascii=False, indent=2)


def measurement_sources(workspace):
    """Retain the public measurement/build code and its fixture oracles too."""
    from source_manifest_inputs import public_support_inputs
    workspace = regular_path(workspace)
    paths = [path for path in public_support_inputs(workspace)
             if path.relative_to(workspace).parts[0] in {'tool', 'scripts'}
             or path.relative_to(workspace).as_posix().startswith('test/fixtures/')]
    paths += [workspace / name for name in ('analysis_options.yaml', '.metadata')
              if (workspace / name).is_file()]
    return {path.relative_to(workspace).as_posix(): digest(regular_path(path))
            for path in sorted(set(paths))}


def measurement_source_parity(workspace, reference):
    actual, expected = measurement_sources(workspace), measurement_sources(reference)
    assert set(actual) == set(expected), 'Measurement tool/oracle inventories differ'
    for name in actual:
        if name.startswith('scripts/') and name.endswith('.ps1'):
            normalize = lambda text: re.sub(r'workspaces(?:-bandu-build-[A-Za-z0-9-]+)?', 'workspaces-OWNED', text)
            assert normalize((workspace / name).read_text(encoding='utf-8-sig')) == normalize(
                (reference / name).read_text(encoding='utf-8-sig')), name
        else:
            assert actual[name] == expected[name], name
    return actual, expected


def measurement_inputs(marker, additional, library, reference):
    inputs = []
    allowed = [regular_path(library), regular_path(reference) / 'artifacts',
               Path('D:/codex-toolchains/benchmarks'), Path('D:/codex-toolchains/fixtures')]
    for path in [marker, *additional]:
        path = regular_path(path)
        assert path.is_file() and path.suffix.lower() in {'.json', '.md', '.txt', '.pdf', '.png'}
        assert any(path.is_relative_to(parent) for parent in allowed), 'Non-owned measurement evidence input'
        assert not any(word in path.name.lower() for word in ('secret', 'credential', 'password')), path.name
        assert path.stat().st_size <= 32 * 1024 * 1024, 'Oversized measurement evidence input'
        if any(item['path'] == str(path) for item in inputs):
            continue
        inputs.append({'path': str(path), 'sha256': digest(path),
                       'preserved': f'measurement-inputs/{len(inputs):03d}-{path.name}'})
    return inputs


def verify_preserved_measurements(manifest, root):
    """Never treat a boolean as proof that the sampler/oracle bytes survive."""
    if 'measurementFiles' not in manifest:
        return {'legacyManifestWithoutMeasurementProvenance': True}
    assert manifest.get('measurementInputsVerified') is True
    for name, expected in manifest['measurementFiles'].items():
        relative_path(name)
        path = regular_path(root / 'measurement-sources' / name)
        assert path.is_relative_to(root) and digest(path) == expected, name
    assert manifest['measurementInputs'], 'Immutable marker input was not sealed'
    for item in manifest['measurementInputs']:
        relative_path(item['preserved'])
        assert item['preserved'].startswith('measurement-inputs/')
        path = regular_path(root / item['preserved'])
        assert path.is_relative_to(root) and digest(path) == item['sha256'], item['preserved']
        assert digest(regular_path(Path(item['path']))) == item['sha256'], 'Measurement evidence input changed'
    return {'measurementFilesVerified': len(manifest['measurementFiles']),
            'measurementInputsVerified': len(manifest['measurementInputs'])}


def verify_sealed_launch(summary, sealed_path, root, entry):
    """Bind an observed process to the exact sealed diagnostic/bundle/tools.

    Consumers must separately join these PID/time bounds to their raw OS CSV
    and workflow evidence. This function does not turn launcher flags into
    performance, visual, foreground or physical-input acceptance.
    """
    import os

    root, sealed_path = regular_path(Path(root)), regular_path(Path(sealed_path))
    assert entry in ENTRIES and sealed_path.is_file()
    manifest_sha = digest(sealed_path)
    manifest = json.loads(sealed_path.read_text(encoding='utf-8-sig'))
    assert manifest['entry'] == entry and manifest['sourceOnly'] is False
    assert manifest['sourceAndBinariesVerified'] is True
    assert regular_path(Path(manifest['library'])) == root
    workspace = regular_path(Path(manifest['workspace']))
    marker = validate_scope(entry, root)
    assert digest(marker) == manifest['markerSha256']
    observed = summary['launchProvenance']
    assert isinstance(observed, dict) and observed['format'] == 'bandu-sealed-memory-launch-v058'
    assert observed['entry'] == entry
    assert regular_path(Path(observed['library'])) == root
    assert regular_path(Path(observed['workspace'])) == workspace
    assert regular_path(Path(observed['sealedManifestPath'])) == sealed_path
    assert observed['sealedManifestSha256'] == observed['sealedManifestSha256After'] == manifest_sha
    process_id = summary['pid']
    assert type(process_id) is int and process_id > 0 and observed['processId'] == process_id
    times = [observed[key] for key in ('prelaunchUtcMs','processObservedUtcMs','completedUtcMs')]
    assert all(type(value) is int and value > 0 for value in times)
    assert times[0] <= times[1] <= times[2]
    process_observation_path = regular_path(root / 'launch-provenance.json')
    process_observation = json.loads(process_observation_path.read_text(encoding='utf-8-sig'))
    before_keys = ('format','entry','library','workspace','sealedManifestPath',
                   'sealedManifestSha256','executablePath','executableSha256',
                   'prelaunchUtcMs','processId','processMainModulePath','processObservedUtcMs',
                   'bundleFilesBefore','measurementFilesBefore','measurementInputsBefore')
    assert all(process_observation[key] == observed[key] for key in before_keys)
    assert all(process_observation[key] is None for key in
               ('completedUtcMs','sealedManifestSha256After','bundleFilesAfter',
                'measurementFilesAfter','measurementInputsAfter'))
    prefix = 'build/windows/x64/runner/Release/'
    expected_bundle = {}
    for name, expected in manifest['files'].items():
        relative_path(name)
        assert isinstance(expected, str) and re.fullmatch(r'[0-9a-f]{64}', expected)
        if name.startswith(prefix):
            expected_bundle[name[len(prefix):]] = expected
        else:
            source = regular_path(root / 'sources' / name)
            assert source.is_relative_to(root) and digest(source) == expected, name
    assert {'bandu_reader.exe','data/app.so','flutter_windows.dll'} <= set(expected_bundle)
    assert entry in manifest['files'] and 'lib/main.dart' in manifest['files']
    bundle = regular_path(root / 'binaries')
    actual_bundle = {}
    for directory, directories, names in os.walk(bundle, followlinks=False):
        for name in [*directories, *names]:
            path = regular_path(Path(directory) / name)
            assert path.is_relative_to(bundle)
        for name in names:
            path = regular_path(Path(directory) / name)
            assert path.is_file()
            actual_bundle[path.relative_to(bundle).as_posix()] = digest(path)
    assert actual_bundle == expected_bundle, 'Actual preserved bundle inventory/bytes differ'
    assert observed['bundleFilesBefore'] == observed['bundleFilesAfter'] == expected_bundle
    executable = regular_path(bundle / 'bandu_reader.exe')
    assert regular_path(Path(observed['executablePath'])) == executable
    assert regular_path(Path(observed['processMainModulePath'])) == executable
    assert observed['executableSha256'] == digest(executable) == expected_bundle['bandu_reader.exe']
    measurement = verify_preserved_measurements(manifest, root)
    expected_tools = manifest['measurementFiles']
    sampler = {'lib/full_app_diagnostics_main.dart':'scripts/benchmark-full-app.ps1',
               'lib/pdf_diagnostics_main.dart':'scripts/benchmark-pdfs.ps1',
               'lib/comic_diagnostics_main.dart':'scripts/benchmark-comics.ps1'}[entry]
    assert {'scripts/measurement-launch.ps1','scripts/process-memory.ps1',sampler} <= set(expected_tools)
    assert observed['measurementFilesBefore'] == observed['measurementFilesAfter'] == expected_tools
    for name, expected in expected_tools.items():
        relative_path(name)
        actual = regular_path(workspace / name)
        assert actual.is_relative_to(workspace) and digest(actual) == expected, name
    expected_inputs = {regular_path(Path(item['path'])): item['sha256'] for item in manifest['measurementInputs']}
    assert len(expected_inputs) == len(manifest['measurementInputs']) and marker in expected_inputs
    for key in ('measurementInputsBefore','measurementInputsAfter'):
        raw = observed[key]
        assert isinstance(raw, dict)
        normalized = {regular_path(Path(name)): expected for name, expected in raw.items()}
        assert len(normalized) == len(raw) and normalized == expected_inputs
    return {'sealedManifestPath': str(sealed_path), 'sealedManifestSha256': manifest_sha,
            'processId': process_id, 'entry': entry, 'executablePath': str(executable),
            'executableSha256': expected_bundle['bandu_reader.exe'],
            'prelaunchUtcMs': times[0], 'processObservedUtcMs': times[1], 'completedUtcMs': times[2],
            'processObservationPath': str(process_observation_path),
            'processObservationSha256': digest(process_observation_path),
            'bundleFilesVerified': len(expected_bundle), **measurement}
