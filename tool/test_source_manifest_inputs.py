"""Regression for vendored hooks/configuration omitted by older manifests."""
from pathlib import Path
import tempfile
import unittest

from source_manifest_inputs import public_support_inputs, source_inputs


class SourceInputTests(unittest.TestCase):
    def test_public_test_root_and_nested_examples_are_copied_with_cache_excluded(self):
        with tempfile.TemporaryDirectory(prefix='bandu-public-inputs-') as directory:
            root = Path(directory)
            included = {'test/answer_test.dart', 'test/helpers/clock.dart',
                        'test/fixtures/examples/test/source.md',
                        'integration_test/native_test.dart', 'test_driver/driver.dart',
                        'tool/tests/test_manifest.py', 'scripts/windows-task.ps1'}
            excluded = {'test/.dart_tool/package_config.json', 'tool/__pycache__/module.pyc',
                        'integration_test/build/generated.dart'}
            for name in included | excluded:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('synthetic', encoding='utf-8')
            actual = {p.relative_to(root).as_posix() for p in public_support_inputs(root)}
            self.assertEqual(actual, included)
            # An omitted newly added test must change the inventory; equality
            # of production input hashes alone would miss this regression.
            added = root / 'test/new_return_test.dart'
            added.write_text('new actual assertion', encoding='utf-8')
            self.assertEqual(len(public_support_inputs(root)), len(included) + 1)
            private = root / 'test/key.properties'
            private.write_text('not a public fixture', encoding='utf-8')
            with self.assertRaises(AssertionError):
                public_support_inputs(root)

    def test_native_hooks_vendor_provenance_and_platform_sources_are_frozen(self):
        with tempfile.TemporaryDirectory(prefix='bandu-source-inputs-') as directory:
            root = Path(directory)
            included = {
                'pubspec.yaml', 'pubspec.lock', 'lib/main.dart',
                'third_party/pdfrx_engine/lib/engine.dart',
                'third_party/pdfrx_engine/hook/build.dart',
                'third_party/pdfrx_engine/native/engine.cc',
                'third_party/pdfrx_engine/pubspec.yaml',
                'third_party/pdfrx_engine/LICENSE',
                'third_party/pdfrx_engine/UPSTREAM.json',
                'third_party/pdfrx/assets/pdfium.wasm',
                'windows/runner/main.cpp', 'android/app/src/main/MainActivity.kt',
                'android/gradle/wrapper/gradle-wrapper.properties',
            }
            excluded = {
                'android/local.properties', 'android/key.properties',
                'android/app/secret.jks', 'android/.gradle/cache.bin',
                'windows/flutter/ephemeral/generated_config.cmake',
                'windows/flutter/generated_plugin_registrant.cc',
                'android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java',
                'third_party/pdfrx_engine/example/fixture.pdf',
                'third_party/pdfrx_engine/test/payload.pdf',
                'third_party/pdfrx_engine/.dart_tool/package_config.json',
            }
            for name in included | excluded:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('synthetic', encoding='utf-8')
            actual = {p.relative_to(root).as_posix() for p in source_inputs(root)}
            self.assertEqual(included, actual)


if __name__ == '__main__':
    unittest.main()
