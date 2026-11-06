"""Freeze native-test inputs and preserve the complete built Profile bundle.

This establishes provenance only. Successful UI execution and independent data
and visual reviews remain separate evidence.
"""
import argparse
import datetime
import json
from pathlib import Path
import re
import shutil

from diagnostic_provenance import digest, regular_path, relative_path, verify_target, write_new
from source_manifest_inputs import source_inputs

ENTRIES = {
    'integration_test/v1_completion_reader_test.dart',
    'integration_test/selective_restore_reader_test.dart',
}


def inputs(root):
    paths = set(source_inputs(root))
    for folder in ('test', 'integration_test', 'test_driver'):
        for path in (root / folder).rglob('*'):
            if not path.is_file() or '__pycache__' in path.parts:
                continue
            regular_path(path)
            assert path.suffix.lower() not in {'.secret', '.keystore', '.jks'}, path
            paths.add(path)
    for name in ('analysis_options.yaml', 'scripts/windows-task.ps1',
                 'scripts/env.ps1', 'scripts/prepare-windows.ps1',
                 'test_driver/integration_driver.dart',
                 'tool/diagnostic_provenance.py', 'tool/source_manifest_inputs.py',
                 'tool/native_provenance_v058.py', 'tool/verify_v058_native.py',
                 'tool/verify_selective_restore_native_v058.py'):
        paths.add(root / name)
    return {path.relative_to(root).as_posix(): digest(regular_path(path))
            for path in sorted(paths)}


def compare(reference, workspace):
    left, right = inputs(reference), inputs(workspace)
    # Workspace-specific ASCII junction names in this script are intentional.
    alias_script = 'scripts/windows-task.ps1'
    assert set(left) == set(right), 'Native input inventories differ'
    normalize_alias = lambda text: re.sub(r'workspaces(?:-bandu-build-[A-Za-z0-9-]+)?', 'workspaces-OWNED', text)
    assert normalize_alias((reference / alias_script).read_text(encoding='utf-8-sig')) == normalize_alias(
        (workspace / alias_script).read_text(encoding='utf-8-sig')), 'Native build script differs beyond its owned alias'
    for name in left:
        if name != alias_script:
            assert left[name] == right[name], f'Native input differs: {name}'
    return right, left


def verify_frozen(root, files):
    assert inputs(root) == files, 'Native source/test/fixture inputs changed'


def preserve_bundle(bundle, destination):
    regular_path(bundle)
    inventory = {}
    for path in sorted(bundle.rglob('*')):
        regular_path(path)
        if path.is_file():
            name = path.relative_to(bundle).as_posix()
            relative_path(name)
            inventory[name] = digest(path)
    assert {'bandu_reader.exe', 'flutter_windows.dll', 'data/app.so'} <= inventory.keys(), 'Incomplete Profile bundle'
    assert not destination.exists(), 'Never overwrite native binary evidence'
    for name, expected in inventory.items():
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(bundle / name, target)
        assert digest(target) == expected, name
    assert inventory == {path.relative_to(bundle).as_posix(): digest(path)
                         for path in bundle.rglob('*') if path.is_file()}, 'Bundle changed during preservation'
    return inventory


def freeze(args):
    root, reference = regular_path(args.workspace), regular_path(args.reference_source)
    assert root == Path('D:/codex-toolchains/builds/bandu-build-v058-diagnostics-r1').resolve()
    assert reference == Path('D:/codex-toolchains/authoring/bandu-build-v058-source').resolve()
    output = regular_path(args.output)
    assert output.parent == reference / 'artifacts' and not output.exists()
    files, reference_files = compare(reference, root)
    write_new(output, {
        'format': 'bandu-native-v058-inputs-r1', 'sourceOnly': True,
        'workspace': str(root), 'referenceSource': str(reference), 'entry': args.entry,
        'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'files': files, 'referenceFiles': reference_files,
        'workspaceAliasScriptDifferenceAllowed': 'scripts/windows-task.ps1',
        'acceptanceProven': False,
    })
    return {'verified': True, 'files': len(files), 'sources': str(output)}


def seal(args):
    sources = regular_path(args.sources)
    frozen = json.loads(sources.read_text(encoding='utf-8-sig'))
    assert frozen['format'] == 'bandu-native-v058-inputs-r1' and frozen['sourceOnly']
    root, reference = regular_path(Path(frozen['workspace'])), regular_path(Path(frozen['referenceSource']))
    assert root == Path('D:/codex-toolchains/builds/bandu-build-v058-diagnostics-r1').resolve()
    assert reference == Path('D:/codex-toolchains/authoring/bandu-build-v058-source').resolve()
    assert frozen['entry'] in ENTRIES
    verify_frozen(root, frozen['files'])
    verify_frozen(reference, frozen['referenceFiles'])
    config = root / 'windows/flutter/ephemeral/generated_config.cmake'
    verify_target(config.read_text(encoding='utf-8'), frozen['entry'], root)
    output, log = regular_path(args.output), regular_path(args.log)
    assert output.parent == root / 'artifacts' and output.name.startswith('native-provenance-v058-')
    assert not output.exists() and log.parent == root / 'artifacts'
    output.mkdir()
    binaries = preserve_bundle(root / 'build/windows/x64/runner/Profile', output / 'binaries')
    for name, expected in frozen['files'].items():
        relative_path(name)
        destination = output / 'sources' / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, destination)
        assert digest(destination) == expected, name
    log_digest = digest(log)
    shutil.copyfile(log, output / 'run.log')
    assert digest(output / 'run.log') == log_digest
    verify_frozen(root, frozen['files'])
    verify_frozen(reference, frozen['referenceFiles'])
    evidence = {
        **frozen, 'sourceOnly': False, 'sourceAndBundlePreserved': True,
        'sourceManifest': str(sources), 'sourceManifestSha256': digest(sources),
        'preserved': str(output), 'binaryMode': 'Profile', 'binaries': binaries,
        'generatedConfigSha256': digest(config), 'logSha256': log_digest,
        'ordinaryReleaseOrPerformanceProven': False,
        'nativeExecutionSuccessInferredByThisTool': False,
    }
    write_new(output / 'manifest.json', evidence)
    return {'verified': True, 'files': len(frozen['files']), 'binaries': len(binaries), 'preserved': str(output)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    pre = sub.add_parser('freeze')
    pre.add_argument('--workspace', type=Path, required=True)
    pre.add_argument('--reference-source', type=Path, required=True)
    pre.add_argument('--entry', choices=sorted(ENTRIES), required=True)
    pre.add_argument('--output', type=Path, required=True)
    post = sub.add_parser('seal')
    post.add_argument('--sources', type=Path, required=True)
    post.add_argument('--output', type=Path, required=True)
    post.add_argument('--log', type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(freeze(args) if args.command == 'freeze' else seal(args)))


if __name__ == '__main__':
    main()
