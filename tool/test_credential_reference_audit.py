import hashlib
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

from credential_reference_audit import audit_cipher, audit_portable_profiles, profile_slot


class CredentialReferenceAuditTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='bandu-cipher-audit-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.db = sqlite3.connect(self.root / 'reader.sqlite')
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE api_profiles(id TEXT PRIMARY KEY,config TEXT)')
        for table, field in [('ai_explanations', 'profile'),
                             ('analysis_outputs', 'profile_json'),
                             ('report_versions', 'profile_json')]:
            self.db.execute(f'CREATE TABLE {table}({field} TEXT)')
        (self.root / 'secrets').mkdir()

    def profile(self, ref=None, *, logical='one', rowid=1):
        config = {'id': logical}
        if ref is not None:
            config['credentialRef'] = ref
        self.db.execute('DELETE FROM api_profiles')
        self.db.execute('INSERT INTO api_profiles(rowid,id,config) VALUES(?,?,?)',
                        (rowid, 'one', json.dumps(config)))
        self.db.commit()

    def test_legacy_uses_logical_slot(self):
        self.profile()
        self.assertEqual(profile_slot(self.db, 'one'), 'one')
        with self.assertRaises(AssertionError):
            profile_slot(self.db, 'one', require_fresh=True)

    def test_fresh_slot_is_read_from_database_not_logical_file(self):
        slot = 'credential_' + 'a' * 32
        self.profile(slot)
        ciphertext = b'independent-synthetic-ciphertext'
        (self.root / 'secrets' / f'{slot}.secret').write_bytes(ciphertext)
        (self.root / 'secrets/one.secret').write_bytes(b'unrelated-old-cipher')
        digest = hashlib.sha256(ciphertext).hexdigest()
        result = audit_cipher(self.root, 'one', digest, 'synthetic-key',
                              require_fresh=True)
        self.assertEqual(result['credentialSlot'], slot)

    def test_portable_snapshot_rejects_any_device_reference(self):
        for rowid in [0, -7, 1]:
            with self.subTest(rowid=rowid):
                self.profile('credential_' + 'b' * 32, rowid=rowid)
                with self.assertRaises(AssertionError):
                    profile_slot(self.db, 'one', portable=True)
        self.profile()
        self.assertEqual(profile_slot(self.db, 'one', portable=True), 'one')

    def test_portable_scan_checks_every_supported_row_including_negative_rowids(self):
        self.profile()
        for table, field in [('api_profiles', 'config'), ('ai_explanations', 'profile'),
                             ('analysis_outputs', 'profile_json'),
                             ('report_versions', 'profile_json')]:
            for rowid in [-7, 0, 2]:
                with self.subTest(table=table, rowid=rowid):
                    raw = json.dumps({'id': 'other', 'credentialRef': 'foreign_slot'})
                    if table == 'api_profiles':
                        self.db.execute(f'INSERT INTO {table}(rowid,id,{field}) VALUES(?,?,?)',
                                        (rowid, 'other', raw))
                    else:
                        self.db.execute(f'INSERT INTO {table}(rowid,{field}) VALUES(?,?)',
                                        (rowid, raw))
                    with self.assertRaises(AssertionError):
                        audit_portable_profiles(self.db)
                    self.db.execute(f'DELETE FROM {table} WHERE rowid=?', (rowid,))
        self.assertEqual(audit_portable_profiles(self.db), {
            'api_profiles': 1, 'ai_explanations': 0,
            'analysis_outputs': 0, 'report_versions': 0,
        })

    def test_portable_null_reference_and_oversized_profile_are_rejected(self):
        self.profile()
        for config in [{'id': 'one', 'credentialRef': None},
                       {'id': 'one', 'padding': 'x' * 17000}]:
            self.db.execute('UPDATE api_profiles SET config=?', (json.dumps(config),))
            with self.assertRaises(AssertionError):
                audit_portable_profiles(self.db)

    def test_missing_or_changed_pointer_does_not_use_another_cipher(self):
        self.profile('credential_' + 'c' * 32)
        cipher = b'other-ciphertext'
        (self.root / 'secrets/one.secret').write_bytes(cipher)
        with self.assertRaises(FileNotFoundError):
            audit_cipher(self.root, 'one', hashlib.sha256(cipher).hexdigest(),
                         'synthetic-key', require_fresh=True)

    def test_invalid_slots_and_logical_identity_are_rejected(self):
        for slot in ['../outside', 'CON', 'x' * 129, '', 'foreign_slot']:
            with self.subTest(slot=slot):
                self.profile(slot)
                with self.assertRaises(AssertionError):
                    profile_slot(self.db, 'one', require_fresh=True)
        self.profile(logical='another')
        with self.assertRaises(AssertionError):
            profile_slot(self.db, 'one')

    def test_wrong_hash_and_plaintext_cipher_are_rejected(self):
        self.profile()
        ciphertext = b'contains-synthetic-key-in-plain'
        (self.root / 'secrets/one.secret').write_bytes(ciphertext)
        for digest in ['0' * 64, hashlib.sha256(ciphertext).hexdigest()]:
            with self.subTest(digest=digest):
                with self.assertRaises(AssertionError):
                    audit_cipher(self.root, 'one', digest, 'synthetic-key')


if __name__ == '__main__':
    unittest.main()
