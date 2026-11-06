"""Exercise the native auditor's exact scope and imported-profile contract.

No native acceptance, SQLite, credential or image evidence is created/read.
Canonical-path checks are independently exercised on existing real paths; an
identity canonical resolver isolates the membership checks in the other cases.
"""
import os
import copy
from pathlib import Path
import unittest
from unittest.mock import patch

import verify_selective_restore_native_v058 as auditor


class ReachedFixtureRead(Exception):
    pass


class ImportedProfileContractTest(unittest.TestCase):
    def setUp(self):
        self.source = dict(id='synthetic-native057', name='offline profile',
                           baseUrl='https://example.invalid', model='offline',
                           isDefault=True, timeoutSeconds=90, retries=2,
                           maxTokens=2048, requestUsage=False,
                           pricing={'model': 'offline', 'input': 1, 'output': 2})
        self.mapped = 'restore_fixture_1'
        self.imported = {**copy.deepcopy(self.source), 'id': self.mapped, 'isDefault': False}

    def test_only_id_and_live_imported_default_are_rewritten(self):
        original = copy.deepcopy(self.source)
        auditor.verify_imported_profile(self.source, self.imported, self.mapped)
        self.assertEqual(self.source, original)
        for default in (False, None):
            source = {**self.source, 'isDefault': default}
            auditor.verify_imported_profile(source, self.imported, self.mapped)
        legacy = {k: v for k, v in self.source.items() if k != 'isDefault'}
        auditor.verify_imported_profile(legacy, self.imported, self.mapped)

    def test_imported_default_must_be_actual_false_and_correct_identity(self):
        for patch in ({'isDefault': True}, {'isDefault': 0}, {'isDefault': None},
                      {'id': self.source['id']}):
            with self.subTest(patch=patch), self.assertRaisesRegex(AssertionError, 'Imported profile'):
                auditor.verify_imported_profile(self.source, {**self.imported, **patch}, self.mapped)

    def test_missing_extra_or_changed_non_default_fields_are_rejected(self):
        for key in self.imported:
            with self.subTest(missing=key), self.assertRaisesRegex(AssertionError, 'Imported profile'):
                auditor.verify_imported_profile(self.source, {k: v for k, v in self.imported.items() if k != key}, self.mapped)
        for key, value in [('name', 'changed'), ('baseUrl', 'https://other.invalid'),
                           ('model', 'changed'), ('timeoutSeconds', 91), ('retries', 1),
                           ('timeoutSeconds', 90.0), ('maxTokens', 4096),
                           ('requestUsage', True), ('requestUsage', 0), ('extra', 'not allowed')]:
            with self.subTest(changed=key), self.assertRaisesRegex(AssertionError, 'Imported profile'):
                auditor.verify_imported_profile(self.source, {**self.imported, key: value}, self.mapped)

    def test_nested_pricing_is_preserved_exactly(self):
        altered = copy.deepcopy(self.imported)
        altered['pricing']['output'] = 3
        with self.assertRaisesRegex(AssertionError, 'Imported profile'):
            auditor.verify_imported_profile(self.source, altered, self.mapped)


class NativeScopeTest(unittest.TestCase):
    def run_scope(self, root, output):
        with patch.object(auditor, 'canonical', side_effect=lambda path: Path(os.path.abspath(path))), \
                patch.object(auditor, 'load', side_effect=ReachedFixtureRead):
            return auditor.audit(root, output)

    def test_all_four_fixed_workspaces_reach_fixture_validation(self):
        for workspace in (auditor.AUTHOR, auditor.BUILD, auditor.DIAGNOSTICS, auditor.WORKSPACE):
            with self.subTest(workspace=str(workspace)):
                with self.assertRaises(ReachedFixtureRead):
                    self.run_scope(workspace / 'artifacts/integration/selective-restore-v058-scope',
                                   workspace / 'artifacts/native-scope-check-never-written.json')

    def test_unlisted_lookalike_workspace_is_rejected_before_fixture_read(self):
        for workspace in (auditor.DIAGNOSTICS.parent / 'bandu-build-v058-diagnostics-r2',
                          auditor.DIAGNOSTICS.parent / 'unrelated',
                          Path('C:/Users/Admin/Documents/unrelated')):
            with self.subTest(workspace=str(workspace)):
                with self.assertRaisesRegex(AssertionError, 'Not an explicitly owned'):
                    self.run_scope(workspace / 'artifacts/integration/selective-restore-v058-scope',
                                   auditor.AUTHOR / 'artifacts/native-scope-check-never-written.json')

    def test_wrong_prefix_and_nested_fixture_are_rejected(self):
        base = auditor.DIAGNOSTICS / 'artifacts/integration'
        for root in (base / 'selective-restore-v057-scope',
                     base / 'v1-completion-v058-scope',
                     base / 'nested/selective-restore-v058-scope'):
            with self.subTest(root=str(root)):
                with self.assertRaisesRegex(AssertionError, 'Not an explicitly owned'):
                    self.run_scope(root, auditor.AUTHOR / 'artifacts/native-scope-check-never-written.json')

    def test_unlisted_or_nested_output_directory_is_rejected(self):
        root = auditor.DIAGNOSTICS / 'artifacts/integration/selective-restore-v058-scope'
        for output in (auditor.DIAGNOSTICS.parent / 'unrelated/artifacts/check.json',
                       auditor.DIAGNOSTICS / 'artifacts/nested/check.json'):
            with self.subTest(output=str(output)):
                with self.assertRaisesRegex(AssertionError, 'Audit output must be in an owned'):
                    self.run_scope(root, output)

    def test_append_only_output_stays_enforced(self):
        with patch.object(Path, 'exists', return_value=True), \
                self.assertRaisesRegex(AssertionError, 'append-only'):
            self.run_scope(auditor.DIAGNOSTICS / 'artifacts/integration/selective-restore-v058-scope',
                           auditor.AUTHOR / 'artifacts/native-scope-check-never-written.json')

    def test_real_existing_wrong_root_is_rejected_without_mocking(self):
        with self.assertRaisesRegex(AssertionError, 'Not an explicitly owned'):
            auditor.audit(auditor.DIAGNOSTICS / 'artifacts/integration',
                          auditor.AUTHOR / 'artifacts/native-scope-check-never-written.json')


if __name__ == '__main__':
    unittest.main()
