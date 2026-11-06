"""Synchronize exact public runtime/test inputs into the owned EPUB test mirror."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import shutil

from source_manifest_inputs import source_inputs


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


parser = argparse.ArgumentParser()
parser.add_argument('--workspace', type=Path, required=True)
parser.add_argument('--revision', type=int, required=True)
parser.add_argument('--all-tests', action='store_true',
                    help='Include the exact current complete test/fixture tree for isolated backend checks.')
args = parser.parse_args()
source = Path(__file__).resolve().parent.parent
target = args.workspace.resolve()
assert target == Path('D:/codex-toolchains/builds/bandu-build-v058-epub-tests-r1').resolve()
assert target.is_dir() and target != source and args.revision > 0
output = target / f'artifacts/source-test-sync-r{args.revision}.json'
assert not output.exists()
tests = [
    'test/epub_auxiliary_ui_test.dart', 'test/epub_image_only_ui_test.dart',
    'test/epub_navigation_ui_test.dart', 'test/epub_visual_resume_ui_test.dart',
    'test/helpers/epub_navigation_scenario.dart', 'test/helpers/real_ui_wait.dart',
    'test/helpers/reveal_control.dart', 'test/reading_workflow_test.dart',
    'test/shelf_templates_ui_test.dart',
    'test/epub_ingest_test.dart', 'test/fixtures/epub-image-only/green.png',
]
if args.all_tests:
    tests = sorted(path.relative_to(source).as_posix()
                   for path in (source / 'test').rglob('*') if path.is_file())
runtime = [path.relative_to(source).as_posix() for path in source_inputs(source)]
all_files = runtime + tests
hashes = {relative: digest(source / relative) for relative in all_files}
for relative, expected in hashes.items():
    destination = target / relative
    assert not destination.is_symlink() and destination.resolve().is_relative_to(target)
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source / relative, destination)
    assert digest(destination) == expected, relative
assert set(runtime) == {path.relative_to(target).as_posix() for path in source_inputs(target)}
assert set(runtime) == {path.relative_to(source).as_posix() for path in source_inputs(source)}
for relative, expected in hashes.items():
    assert digest(source / relative) == expected, f'Authoring input changed during synchronization: {relative}'
result = {'verified': True, 'purpose': 'Isolated EPUB test input synchronization; no native or ordinary build',
          'source': str(source), 'workspace': str(target),
          'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
          'runtimeFiles': len(runtime), 'testAndFixtureFiles': len(tests), 'files': hashes}
with output.open('x', encoding='utf-8') as stream:
    json.dump(result, stream, ensure_ascii=False, indent=2)
print(json.dumps({'verified': True, 'runtimeFiles': len(runtime), 'testAndFixtureFiles': len(tests),
                  'manifest': str(output)}))
