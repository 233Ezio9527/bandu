"""Synthetic auditor-unit evidence; never run/claim native UI acceptance.

Mutated SQLite/JSON/PNG fixtures prove that result.verified=True cannot hide a
wrong source offset, canonical body, quote, skipped-read grant or raw-view claim.
"""
import copy
import json
from pathlib import Path
import shutil
import sqlite3
import tempfile
import unittest

from PIL import Image

import verify_v058_native as audit


class PdfNavigationAuditTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = Path(__file__).resolve().parent.parent
        cls.oracle = audit.pdf_navigation_oracle()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(
            prefix='native-pdf-audit-unit-', dir=self.source / 'artifacts')
        self.root = Path(self.temporary.name).resolve()
        (self.root / 'fixtures').mkdir()
        (self.root / 'originals').mkdir()
        (self.root / 'screenshots').mkdir()
        trusted = self.source / 'test/fixtures/pdf/mixed.pdf'
        for target in ['fixtures/source.pdf', 'originals/source.pdf']:
            shutil.copyfile(trusted, self.root / target)
        for name in audit.PDF_NAVIGATION_SHOTS:
            Image.new('RGB', (640, 360), '#436c56').save(self.root / 'screenshots' / name)
        # Deliberately minimal valid schema32: this is SQL auditor-unit input,
        # never a product-generated library or a screenshot of a real window.
        db = sqlite3.connect(self.root / 'reader.sqlite')
        db.executescript('''
PRAGMA user_version=32;
CREATE TABLE books(id INTEGER PRIMARY KEY,title TEXT,path TEXT,units INTEGER,blocks INTEGER,state TEXT,kind TEXT);
CREATE TABLE original_fingerprints(book_id INTEGER PRIMARY KEY REFERENCES books(id),name TEXT,format TEXT,sha256 TEXT,bytes INTEGER);
CREATE TABLE pdf_documents(book_id INTEGER PRIMARY KEY REFERENCES books(id),pages INTEGER,indexed INTEGER,units INTEGER,blocks INTEGER,status TEXT,algorithm TEXT,source_path TEXT,error TEXT);
CREATE TABLE pdf_pages(book_id INTEGER REFERENCES books(id),ordinal INTEGER,start INTEGER,end INTEGER,hash TEXT,width REAL,height REAL,rotation INTEGER,PRIMARY KEY(book_id,ordinal));
CREATE TABLE blocks(book_id INTEGER REFERENCES books(id),ordinal INTEGER,start INTEGER,body TEXT,PRIMARY KEY(book_id,ordinal));
CREATE TABLE quotes(id INTEGER PRIMARY KEY,book_id INTEGER REFERENCES books(id),start INTEGER,end INTEGER,body TEXT);
CREATE TABLE read_ranges(book_id INTEGER REFERENCES books(id),start INTEGER,end INTEGER,PRIMARY KEY(book_id,start));
CREATE TABLE ai_explanations(id INTEGER PRIMARY KEY,book_id INTEGER REFERENCES books(id));
CREATE TABLE ai_usage_attempts(id INTEGER PRIMARY KEY,book_id INTEGER REFERENCES books(id));
CREATE TABLE analysis_jobs(id INTEGER PRIMARY KEY,book_id INTEGER REFERENCES books(id));
CREATE TABLE reports(id INTEGER PRIMARY KEY,book_id INTEGER REFERENCES books(id));
''')
        original = str(self.root / 'originals/source.pdf')
        blocks = [page for page in self.oracle['pages'] if page['text']]
        db.execute('INSERT INTO books VALUES(?,?,?,?,?,?,?)',
                   (1, 'PDF 来源返回', original, self.oracle['units'], len(blocks), 'ready', 'pdf'))
        db.execute('INSERT INTO original_fingerprints VALUES(?,?,?,?,?)',
                   (1, 'PDF 来源返回.pdf', 'pdf', audit.PDF_NAVIGATION_SHA256, self.oracle['sourceBytes']))
        db.execute('INSERT INTO pdf_documents VALUES(?,?,?,?,?,?,?,?,?)',
                   (1, 8, 8, self.oracle['units'], len(blocks), 'complete',
                    'pdfrx-engine-0.6.1-structured-v1', original, ''))
        for page in self.oracle['pages']:
            db.execute('INSERT INTO pdf_pages VALUES(?,?,?,?,?,?,?,?)',
                       (1, *[page[key] for key in ('ordinal', 'start', 'end', 'hash', 'width', 'height', 'rotation')]))
        for ordinal, page in enumerate(blocks):
            db.execute('INSERT INTO blocks VALUES(?,?,?,?)',
                       (1, ordinal, page['start'], page['text'] + '\n'))
        self.selection = {'start': 0, 'end': 20, 'text': audit.source_slice(self.oracle['canonical'], 0, 20)}
        db.execute('INSERT INTO quotes VALUES(?,?,?,?,?)',
                   (1, 1, 0, 20, self.selection['text']))
        db.execute('INSERT INTO read_ranges VALUES(?,?,?)', (1, 0, 20))
        db.commit()
        db.close()
        for name in ['before-navigation.sqlite', 'after-navigation.sqlite']:
            shutil.copyfile(self.root / 'reader.sqlite', self.root / name)
        self.fixture = {
            'version': '0.58.0+58', 'schema': 32, 'syntheticOnly': True,
            'scenario': 'pdf-navigation', 'book': 1, 'fixture': 'fixtures/source.pdf',
            'original': 'originals/source.pdf', 'sourceSha256': audit.PDF_NAVIGATION_SHA256,
            'sourceBytes': self.oracle['sourceBytes'], 'pages': 8, 'quote': copy.deepcopy(self.selection),
            'unreadGap': {'start': self.oracle['pages'][1]['start'], 'end': self.oracle['pages'][6]['start']},
            'expectedScreenshots': audit.PDF_NAVIGATION_SHOTS.copy(),
            'rawFileSha256': {'fixtures/source.pdf': audit.PDF_NAVIGATION_SHA256},
        }
        self.result = {
            'verified': True, 'scenario': 'pdf-navigation', 'syntheticOnly': True,
            'requestFactories': 0, 'realApiRequests': 0,
            'screenshots': audit.PDF_NAVIGATION_SHOTS.copy(),
            'before': {'page': 6, 'fraction': .35, 'xFraction': .05, 'zoomRatio': 1.2},
            'afterReturn': {'page': 6, 'fraction': .351, 'xFraction': .051, 'zoomRatio': 1.201},
            'selectionBefore': copy.deepcopy(self.selection), 'selectionAfter': copy.deepcopy(self.selection),
            'navigationHighlightRects': 2, 'expiredNavigationHighlightRects': 0,
            'savedHighlightRectsBefore': 2, 'savedHighlightRectsAfter': 2,
            'returnedWhileSecondHighlightActive': True, 'cancelledBeforeNativeAdoption': True,
            'permissionChecksAcrossSqliteAwait': 2, 'testWarmUpFramesWhilePumpWaits': True,
        }

    def tearDown(self):
        assert self.root.parent == (self.source / 'artifacts').resolve()
        assert self.root.name.startswith('native-pdf-audit-unit-')
        self.temporary.cleanup()

    def mutate(self, sql, args=(), name='after-navigation.sqlite'):
        db = sqlite3.connect(self.root / name)
        try:
            db.execute(sql, args)
            db.commit()
        finally:
            db.close()

    def run_audit(self):
        return audit.pdf_navigation_audit(self.root, self.fixture, self.result)

    def test_valid_synthetic_sql_and_observations_are_separately_labelled(self):
        evidence = self.run_audit()
        self.assertTrue(evidence['independentSql']['fullTextAndEveryPageHashVerified'])
        self.assertEqual(evidence['independentSql']['canonicalUtf16Units'], 2027)
        self.assertEqual(evidence['independentSql']['unreadGapWithoutAnyReadOverlap'], {'start': 843, 'end': 1602})
        self.assertFalse(evidence['nativeUiObservationsIndependentlyProvenBySql'])
        self.assertEqual(len(evidence['screenshots']), 3)

    def test_true_verified_cannot_hide_canonical_block_mutation(self):
        self.mutate("UPDATE blocks SET body='X'||substr(body,2) WHERE ordinal=0")
        with self.assertRaisesRegex(ValueError, 'whole canonical UTF16'):
            self.run_audit()

    def test_true_verified_cannot_hide_wrong_pdf_page_offset(self):
        self.mutate('UPDATE pdf_pages SET start=start+1 WHERE ordinal=2')
        with self.assertRaisesRegex(ValueError, 'page canonical offset'):
            self.run_audit()

    def test_true_verified_cannot_hide_bad_page_hash(self):
        self.mutate("UPDATE pdf_pages SET hash=? WHERE ordinal=5", ('0' * 64,))
        with self.assertRaisesRegex(ValueError, 'page canonical offset/hash'):
            self.run_audit()

    def test_astral_utf16_cannot_be_replaced_with_codepoint_length(self):
        self.mutate('UPDATE pdf_pages SET end=end-3 WHERE ordinal=7')
        with self.assertRaisesRegex(ValueError, 'page canonical offset'):
            self.run_audit()

    def test_scanned_page_cannot_gain_invented_text_units(self):
        self.mutate('UPDATE pdf_pages SET end=end+1 WHERE ordinal=4')
        with self.assertRaisesRegex(ValueError, 'page canonical offset'):
            self.run_audit()

    def test_index_must_be_complete(self):
        self.mutate('UPDATE pdf_documents SET indexed=7')
        with self.assertRaisesRegex(ValueError, 'index is incomplete'):
            self.run_audit()

    def test_every_pdf_page_must_be_present(self):
        self.mutate('DELETE FROM pdf_pages WHERE ordinal=7')
        with self.assertRaisesRegex(ValueError, 'eight-page index'):
            self.run_audit()

    def test_different_text_algorithm_is_refused(self):
        self.mutate("UPDATE pdf_documents SET algorithm='invented-algorithm'")
        with self.assertRaisesRegex(ValueError, 'another source/algorithm'):
            self.run_audit()

    def test_true_verified_cannot_hide_unread_gap_overlap_in_sql(self):
        self.mutate('INSERT INTO read_ranges VALUES(?,?,?)', (1, 1000, 1001))
        with self.assertRaisesRegex(ValueError, 'incorrectly granted read permission'):
            self.run_audit()

    def test_narrow_fake_gap_cannot_hide_real_required_gap(self):
        self.fixture['unreadGap'] = {'start': 843, 'end': 844}
        with self.assertRaisesRegex(ValueError, 'declared unread gap'):
            self.run_audit()

    def test_true_verified_cannot_hide_changed_saved_quote(self):
        self.mutate("UPDATE quotes SET body='not the saved original'")
        with self.assertRaisesRegex(ValueError, 'saved quote source span/body'):
            self.run_audit()

    def test_consistent_forged_selection_is_not_the_prescribed_first_twenty_units(self):
        forged = {'start': 1, 'end': 21, 'text': audit.source_slice(self.oracle['canonical'], 1, 21)}
        self.fixture['quote'] = forged.copy()
        self.result['selectionBefore'] = forged.copy()
        self.result['selectionAfter'] = forged.copy()
        with self.assertRaisesRegex(ValueError, 'independently expected canonical quote'):
            self.run_audit()

    def test_before_after_quote_identity_cannot_change(self):
        self.mutate('UPDATE quotes SET id=2')
        with self.assertRaisesRegex(ValueError, 'rows differ before navigation'):
            self.run_audit()

    def test_ai_ledger_rows_disagree_with_zero_request_flags(self):
        self.mutate('INSERT INTO ai_usage_attempts VALUES(1,1)')
        with self.assertRaisesRegex(ValueError, 'Unexpected PDF navigation AI work'):
            self.run_audit()

    def test_schema_and_foreign_keys_are_checked(self):
        self.mutate('PRAGMA user_version=31')
        with self.assertRaisesRegex(ValueError, 'schema32'):
            self.run_audit()
        self.mutate('PRAGMA user_version=32')
        self.mutate('UPDATE quotes SET book_id=99')
        with self.assertRaisesRegex(ValueError, 'Foreign-key failure'):
            self.run_audit()

    def test_full_fixture_bytes_not_only_declared_sha_are_verified(self):
        (self.root / 'fixtures/source.pdf').write_bytes(b'forged PDF')
        with self.assertRaisesRegex(ValueError, 'fixture full bytes'):
            self.run_audit()

    def test_full_managed_original_bytes_are_verified(self):
        (self.root / 'originals/source.pdf').write_bytes(b'forged original')
        with self.assertRaisesRegex(ValueError, 'Managed PDF original full bytes'):
            self.run_audit()

    def test_unowned_original_path_is_refused_before_read(self):
        self.fixture['original'] = '../outside.pdf'
        with self.assertRaisesRegex(ValueError, 'Non-owned relative'):
            self.run_audit()

    def test_raw_view_tolerance_and_nonfinite_values_are_rejected(self):
        for field, value in [('fraction', .4), ('xFraction', .1), ('zoomRatio', 1.21), ('zoomRatio', float('nan'))]:
            with self.subTest(field=field, value=value):
                old = self.result['afterReturn'][field]
                self.result['afterReturn'][field] = value
                with self.assertRaises(ValueError):
                    self.run_audit()
                self.result['afterReturn'][field] = old

    def test_boolean_offset_is_not_a_canonical_integer(self):
        self.result['selectionBefore']['start'] = False
        with self.assertRaisesRegex(ValueError, 'Invalid canonical PDF selection'):
            self.run_audit()

    def test_native_highlight_and_revocation_observations_cannot_be_dropped(self):
        for field, value in [('navigationHighlightRects', 0), ('expiredNavigationHighlightRects', 1),
                             ('savedHighlightRectsAfter', 0), ('returnedWhileSecondHighlightActive', False),
                             ('cancelledBeforeNativeAdoption', False), ('permissionChecksAcrossSqliteAwait', 1)]:
            with self.subTest(field=field):
                previous = self.result[field]
                self.result[field] = value
                with self.assertRaises(ValueError):
                    self.run_audit()
                self.result[field] = previous

    def test_screenshot_set_is_exact(self):
        Image.new('RGB', (640, 360)).save(self.root / 'screenshots/extra.png')
        with self.assertRaisesRegex(ValueError, 'Screenshot set differs'):
            self.run_audit()

    def test_screenshots_must_be_decodable_pngs(self):
        (self.root / 'screenshots' / audit.PDF_NAVIGATION_SHOTS[1]).write_bytes(b'not a png')
        with self.assertRaises(OSError):
            self.run_audit()


if __name__ == '__main__':
    unittest.main()
