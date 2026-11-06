"""Guard against accepting a stale native fixture or an incomplete AOT bundle."""
from pathlib import Path
import tempfile
import unittest

from native_provenance_v058 import digest, preserve_bundle, verify_frozen


class NativeProvenanceTests(unittest.TestCase):
    def test_preserves_every_bundle_file_and_refuses_incomplete_or_existing_output(self):
        with tempfile.TemporaryDirectory(prefix='native-provenance-') as folder:
            root = Path(folder)
            bundle = root / 'Profile'
            bundle.mkdir()
            (bundle / 'bandu_reader.exe').write_bytes(b'exe')
            (bundle / 'flutter_windows.dll').write_bytes(b'engine')
            with self.assertRaisesRegex(AssertionError, 'Incomplete'):
                preserve_bundle(bundle, root / 'failed')
            self.assertFalse((root / 'failed').exists())
            for name, body in {'data/app.so': b'aot', 'data/flutter_assets/native_assets.json': b'{}',
                               'sqlite3.dll': b'sqlite', 'pdfium.dll': b'pdf'}.items():
                path = bundle / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(body)
            output = root / 'preserved'
            result = preserve_bundle(bundle, output)
            self.assertEqual(len(result), 6)
            for name, expected in result.items():
                self.assertEqual(digest(output / name), expected)
            with self.assertRaisesRegex(AssertionError, 'overwrite'):
                preserve_bundle(bundle, output)
            (bundle / 'data/app.so').write_bytes(b'overwritten by another build')
            self.assertEqual((output / 'data/app.so').read_bytes(), b'aot')

    def test_rejects_changed_or_added_inputs_not_only_changed_runtime(self):
        from unittest.mock import patch
        frozen = {'lib/main.dart': 'a', 'test/helper.dart': 'b', 'test/fixtures/source.md': 'c'}
        with patch('native_provenance_v058.inputs', return_value=dict(frozen)):
            verify_frozen(Path('unused'), frozen)
        for actual in [{**frozen, 'test/fixtures/source.md': 'different'},
                       {**frozen, 'test/new_case.dart': 'new'},
                       {'lib/main.dart': 'a', 'test/helper.dart': 'b'}]:
            with self.subTest(actual=actual), patch('native_provenance_v058.inputs', return_value=actual):
                with self.assertRaisesRegex(AssertionError, 'inputs changed'):
                    verify_frozen(Path('unused'), frozen)


if __name__ == '__main__':
    unittest.main()
