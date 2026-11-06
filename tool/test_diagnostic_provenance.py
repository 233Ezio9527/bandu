import json
from pathlib import Path
import tempfile
import unittest
import subprocess
import sys
import shutil
import os

from diagnostic_provenance import (relative_path, validate_scope, verify_target, write_new,
                                  measurement_sources, measurement_source_parity,
                                  measurement_inputs, verify_preserved_measurements)


class DiagnosticProvenanceTests(unittest.TestCase):
    def test_actual_freeze_seal_and_recheck_cli_preserve_measurement_code_after_build_overwrite(self):
        with tempfile.TemporaryDirectory(prefix='measurement-cli-') as folder:
            parent = Path(folder)
            workspace = parent / 'bandu-build-test'
            for name in ('lib', 'assets', 'third_party', 'android', 'windows', 'tool', 'scripts', 'test/fixtures'):
                (workspace / name).mkdir(parents=True, exist_ok=True)
            for name in ('diagnostic_provenance.py', 'source_manifest_inputs.py', 'freeze_memory_sources.py',
                         'seal_memory_binaries.py', 'verify_preserved_memory.py'):
                shutil.copyfile(Path(__file__).with_name(name), workspace / 'tool' / name)
            for name, text in {'lib/pdf_diagnostics_main.dart': 'void main() {}', 'pubspec.yaml': 'fixture',
                               'pubspec.lock': 'fixture', 'scripts/process-memory.ps1': 'synthetic sampler',
                               'test/fixtures/expected.json': '{}'}.items():
                (workspace / name).write_text(text, encoding='utf-8')
            root = parent / 'pdf-v058-cli-test'
            root.mkdir()
            marker = root / 'pdf-probe-input.json'
            marker.write_text(json.dumps({'synthetic': True, 'realRequests': 0, 'cycles': 30,
                                          'books': [{}, {}], 'alternateModes': True}), encoding='utf-8')
            oracle = root / 'oracle.json'
            oracle.write_text('{"known":"input"}', encoding='utf-8')
            config = workspace / 'windows/flutter/ephemeral/generated_config.cmake'
            config.parent.mkdir(parents=True)
            config.write_text('"FLUTTER_TARGET=lib/pdf_diagnostics_main.dart"', encoding='utf-8')
            bundle = workspace / 'build/windows/x64/runner/Release'
            (bundle / 'data').mkdir(parents=True)
            for name in ('bandu_reader.exe', 'flutter_windows.dll', 'data/app.so'):
                (bundle / name).write_bytes(b'explicitly synthetic bundle fixture')

            def run(script, *arguments):
                return subprocess.run([sys.executable, str(workspace / 'tool' / script), *map(str, arguments)],
                                      cwd=workspace, capture_output=True, text=True, check=False)

            sources, sealed = parent / 'sources.json', parent / 'sealed.json'
            if os.name == 'nt':
                import _winapi
                alias = parent / 'bandu-build-aliased'
                try:
                    _winapi.CreateJunction(str(workspace), str(alias))
                    rejected_alias = run('freeze_memory_sources.py', '--workspace', alias,
                                         '--reference-source', workspace, '--library', root,
                                         '--entry', 'lib/pdf_diagnostics_main.dart',
                                         '--output', parent / 'aliased-sources.json')
                    self.assertNotEqual(rejected_alias.returncode, 0)
                    self.assertIn('Linked diagnostic path', rejected_alias.stderr)
                    self.assertFalse((parent / 'aliased-sources.json').exists())
                finally:
                    if alias.is_junction():
                        self.assertEqual(alias.resolve(), workspace.resolve())
                        os.rmdir(alias)
            frozen = run('freeze_memory_sources.py', '--workspace', workspace, '--reference-source', workspace,
                         '--library', root, '--entry', 'lib/pdf_diagnostics_main.dart', '--evidence-input', oracle,
                         '--output', sources)
            self.assertEqual(frozen.returncode, 0, frozen.stderr)
            result = run('seal_memory_binaries.py', '--sources', sources, '--output', sealed)
            self.assertEqual(result.returncode, 0, result.stderr)
            value = json.loads(sealed.read_text(encoding='utf-8'))
            self.assertTrue(value['measurementInputsVerified'])
            self.assertIn('scripts/process-memory.ps1', value['measurementFiles'])
            self.assertEqual(len(value['measurementInputs']), 2)
            (bundle / 'data/app.so').write_bytes(b'later ordinary build')
            checked = run('verify_preserved_memory.py', sealed, '--output', parent / 'checked.json')
            self.assertEqual(checked.returncode, 0, checked.stderr)
            if os.name == 'nt':
                # Identical bytes through an owned NTFS junction still cannot
                # qualify as the exact preserved bundle named by the manifest.
                import _winapi
                data = root / 'binaries/data'
                real_data = root / 'binaries/preserved-data-for-junction-test'
                data.rename(real_data)
                try:
                    _winapi.CreateJunction(str(real_data), str(data))
                    self.assertTrue(data.is_junction())
                    aliased = run('verify_preserved_memory.py', sealed, '--output', parent / 'aliased.json')
                    self.assertNotEqual(aliased.returncode, 0)
                    self.assertIn('Linked diagnostic path', aliased.stderr)
                    self.assertFalse((parent / 'aliased.json').exists())
                finally:
                    if data.is_junction():
                        self.assertEqual(data.resolve(), real_data.resolve())
                        os.rmdir(data)  # Only the verified owned junction itself.
                    real_data.rename(data)
            (root / 'measurement-sources/scripts/process-memory.ps1').write_text('changed sampler', encoding='utf-8')
            rejected = run('verify_preserved_memory.py', sealed, '--output', parent / 'tampered.json')
            self.assertNotEqual(rejected.returncode, 0)
            self.assertFalse((parent / 'tampered.json').exists())

    def test_measurement_sampler_auditor_and_fixture_are_sealed_even_when_runtime_is_unchanged(self):
        with tempfile.TemporaryDirectory(prefix='measurement-protocol-') as folder:
            parent = Path(folder)
            workspace, reference = parent / 'work', parent / 'reference'
            contents = {'scripts/process-memory.ps1': 'sampler', 'tool/audit.py': 'audit',
                        'test/fixtures/expected.json': '{}'}
            for name, content in contents.items():
                file = workspace / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(content, encoding='utf-8')
            shutil.copytree(workspace, reference)
            actual, expected = measurement_source_parity(workspace, reference)
            self.assertEqual(set(actual), set(contents))
            self.assertEqual(actual, expected)
            (reference / 'tool/audit.py').write_text('different verifier', encoding='utf-8')
            with self.assertRaises(AssertionError):
                measurement_source_parity(workspace, reference)
            root = parent / 'bandu-full-protocol-test'
            root.mkdir()
            marker = root / 'memory-probe-input.json'
            marker.write_text('{"synthetic":true}', encoding='utf-8')
            before = reference / 'artifacts/before.json'
            before.parent.mkdir()
            before.write_text('{}', encoding='utf-8')
            inputs = measurement_inputs(marker, [before], root, reference)
            for name in actual:
                target = root / 'measurement-sources' / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(workspace / name, target)
            for item in inputs:
                target = root / item['preserved']
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(item['path'], target)
            manifest = {'measurementFiles': actual, 'measurementInputs': inputs,
                        'measurementInputsVerified': True}
            self.assertEqual(verify_preserved_measurements(manifest, root)['measurementFilesVerified'], 3)
            sampler = root / 'measurement-sources/scripts/process-memory.ps1'
            sampler.write_text('sampler tampered after sealing', encoding='utf-8')
            with self.assertRaises(AssertionError):
                verify_preserved_measurements(manifest, root)
            shutil.copyfile(workspace / 'scripts/process-memory.ps1', sampler)
            before.write_text('{"changed":true}', encoding='utf-8')
            with self.assertRaises(AssertionError):
                verify_preserved_measurements(manifest, root)
            outside = parent / 'outside.json'
            outside.write_text('{}', encoding='utf-8')
            with self.assertRaises(AssertionError):
                measurement_inputs(marker, [outside], root, reference)

    def test_freeze_cli_records_pdf_entry_marker_and_exact_source_inventory(self):
        with tempfile.TemporaryDirectory(prefix='image-freeze-test-') as folder:
            parent = Path(folder)
            workspace = parent / 'bandu-build-test'
            for directory in ['lib', 'assets', 'third_party', 'android', 'windows']:
                (workspace / directory).mkdir(parents=True, exist_ok=True)
            (workspace / 'lib/pdf_diagnostics_main.dart').write_text('void main() {}', encoding='utf-8')
            for file in ['pubspec.yaml', 'pubspec.lock']:
                (workspace / file).write_text('fixture', encoding='utf-8')
            root = parent / 'pdf-v058-test'
            root.mkdir()
            (root / 'pdf-probe-input.json').write_text(json.dumps({
                'synthetic': True, 'realRequests': 0, 'cycles': 30,
                'books': [{}, {}], 'alternateModes': True,
                'entry': 'lib/pdf_diagnostics_main.dart',
            }), encoding='utf-8')
            output = parent / 'sources.json'
            command = [sys.executable, str(Path(__file__).with_name('freeze_memory_sources.py')),
                       '--workspace', str(workspace), '--reference-source', str(workspace),
                       '--library', str(root), '--entry', 'lib/pdf_diagnostics_main.dart',
                       '--output', str(output)]
            completed = subprocess.run(command, text=True, capture_output=True, check=False)
            self.assertEqual(completed.returncode, 0, completed.stderr)
            frozen = json.loads(output.read_text(encoding='utf-8'))
            self.assertEqual(frozen['entry'], 'lib/pdf_diagnostics_main.dart')
            self.assertEqual(frozen['marker'], 'pdf-probe-input.json')
            self.assertEqual(len(frozen['markerSha256']), 64)
            self.assertEqual(set(frozen['files']), {'lib/pdf_diagnostics_main.dart', 'pubspec.yaml', 'pubspec.lock'})
            self.assertTrue(frozen['sourceOnly'])
            before = output.read_bytes()
            repeated = subprocess.run(command, text=True, capture_output=True, check=False)
            self.assertNotEqual(repeated.returncode, 0)
            self.assertEqual(output.read_bytes(), before)

    def test_exact_target_handles_cmake_backslashes_and_rejects_wrong_or_duplicate_entry(self):
        workspace = Path('D:/codex-toolchains/builds/bandu-build-v058-validation-r1')
        verify_target('"FLUTTER_TARGET=lib\\\\pdf_diagnostics_main.dart"', 'lib/pdf_diagnostics_main.dart', workspace)
        verify_target('"FLUTTER_TARGET=lib/full_app_diagnostics_main.dart"', 'lib/full_app_diagnostics_main.dart', workspace)
        for config in ['"FLUTTER_TARGET=lib/main.dart"',
                       '"FLUTTER_TARGET=lib/full_app_diagnostics_main.dart"',
                       '"FLUTTER_TARGET=lib/pdf_diagnostics_main.dart" "FLUTTER_TARGET=lib/pdf_diagnostics_main.dart"',
                       '"FLUTTER_TARGET=lib/sub/pdf_diagnostics_main.dart"']:
            with self.assertRaises(AssertionError):
                verify_target(config, 'lib/pdf_diagnostics_main.dart', workspace)

    def test_relative_manifest_paths_cannot_escape_or_alias(self):
        for name in ['../key', 'assets/../../key', '/root/key', 'C:/key',
                     'lib\\main.dart', '.', '', 'lib//main.dart', 'lib/./main.dart']:
            with self.assertRaises(AssertionError):
                relative_path(name)
        self.assertEqual(relative_path('data/app.so').as_posix(), 'data/app.so')

    def test_owned_marker_entry_pair_is_mandatory(self):
        with tempfile.TemporaryDirectory(prefix='image-manifest-test-') as folder:
            parent = Path(folder)
            pdf = parent / 'pdf-v058-test'
            comic = parent / 'comics-v058-test'
            full = parent / 'bandu-full-test'
            for root, kind, entry in [(pdf, 'pdf', 'lib/pdf_diagnostics_main.dart'),
                                      (comic, 'comic', 'lib/comic_diagnostics_main.dart')]:
                root.mkdir()
                marker = {'synthetic': True, 'realRequests': 0, 'cycles': 30,
                          'books': [{}, {}], 'alternateModes': True, 'entry': entry}
                file = root / f'{kind}-probe-input.json'
                file.write_text(json.dumps(marker), encoding='utf-8')
                self.assertEqual(validate_scope(entry, root), file.resolve())
                with self.assertRaises(AssertionError):
                    validate_scope('lib/full_app_diagnostics_main.dart', root)
                marker['realRequests'] = 1
                file.write_text(json.dumps(marker), encoding='utf-8')
                with self.assertRaises(AssertionError):
                    validate_scope(entry, root)
            full.mkdir()
            file = full / 'memory-probe-input.json'
            file.write_text(json.dumps({'synthetic': True, 'realRequests': 0}), encoding='utf-8')
            self.assertEqual(validate_scope('lib/full_app_diagnostics_main.dart', full), file.resolve())
            with self.assertRaises(AssertionError):
                validate_scope('lib/main.dart', full)

    def test_existing_evidence_is_never_overwritten(self):
        with tempfile.TemporaryDirectory(prefix='image-evidence-test-') as folder:
            output = Path(folder) / 'evidence.json'
            write_new(output, {'verified': True})
            before = output.read_bytes()
            with self.assertRaises(FileExistsError):
                write_new(output, {'verified': False})
            self.assertEqual(output.read_bytes(), before)


if __name__ == '__main__':
    unittest.main()
