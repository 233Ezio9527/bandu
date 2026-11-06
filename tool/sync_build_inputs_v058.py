"""Copy exact public058 inputs into an existing owned build; never delete files."""
import argparse
import datetime
from pathlib import Path
import re
import shutil

from diagnostic_provenance import digest, regular_path, write_new
from source_manifest_inputs import EXCLUDED, public_support_inputs, source_inputs

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--workspace', type=Path, required=True)
parser.add_argument('--revision', type=int, required=True)
args = parser.parse_args()
source = regular_path(Path(__file__).parent.parent)
target = regular_path(args.workspace)
assert source == Path('D:/codex-toolchains/authoring/bandu-build-v058-source').resolve()
assert target in {Path(f'D:/codex-toolchains/builds/bandu-build-v058-{kind}-r1').resolve()
                  for kind in ('validation', 'diagnostics')}
assert target.is_dir() and args.revision > 0
output = target / f'artifacts/public-input-sync-v058-r{args.revision}.json'
assert not output.exists()
runtime = {path.relative_to(source).as_posix() for path in source_inputs(source)}
paths = set(source_inputs(source)) | set(public_support_inputs(source))
public_excluded = EXCLUDED - {'test', 'tests', 'example', 'examples'}
paths.add(source / 'analysis_options.yaml')
before_source = {path.relative_to(source).as_posix(): digest(path) for path in paths}
old, copied = {}, {}
for name in sorted(before_source):
    destination = regular_path(target / name)
    destination.parent.mkdir(parents=True, exist_ok=True)
    old[name] = digest(destination) if destination.is_file() else None
    if name.startswith('scripts/') and name.endswith('.ps1'):
        text = (source / name).read_text(encoding='utf-8-sig')
        text = re.sub(r'workspaces(?:-bandu-build-[A-Za-z0-9-]+)?', 'workspaces-' + target.name, text)
        destination.write_text(text, encoding='utf-8')
    else:
        shutil.copyfile(source / name, destination)
        assert digest(destination) == before_source[name], name
    copied[name] = digest(destination)
assert runtime == {path.relative_to(target).as_posix() for path in source_inputs(target)}, 'Runtime inventories differ'
test_folders = ('test', 'integration_test', 'test_driver')
test_inputs = {name for name in before_source if name.split('/')[0] in test_folders}
target_tests = {path.relative_to(target).as_posix()
                for folder in test_folders for path in (target / folder).rglob('*')
                if path.is_file() and not set(path.relative_to(target / folder).parts) & public_excluded}
assert test_inputs == target_tests, 'Public test/helper/fixture inventories differ'
assert all(digest(target / name) == before_source[name] for name in test_inputs), 'Copied test bytes differ'
for name, expected in before_source.items():
    assert digest(source / name) == expected, f'Authoring changed during synchronization: {name}'
write_new(output, {
    'verified': True, 'source': str(source), 'workspace': str(target),
    'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'runtimeFiles': len(runtime), 'testAndFixtureFiles': len(test_inputs),
    'files': copied, 'referenceFiles': before_source,
    'previousHashes': old, 'sourceFilesDeleted': False, 'targetFilesDeleted': False,
    'generatedOrPrivateInputsCopied': False,
    'workspaceAliasScriptRewrite': 'scripts/*.ps1 only',
})
print({'verified': True, 'runtimeFiles': len(runtime), 'publicFiles': len(copied), 'manifest': str(output)})
