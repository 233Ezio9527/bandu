"""Pure current-draft oracle guards; no native/SQLite/PDF/image evidence made."""
import copy
import unittest

from verify_summary_follow_up_native_v058 import validate_summary_reply_draft


class CurrentSummaryDraftGuardTest(unittest.TestCase):
    def setUp(self):
        self.child = {
            'id': 27, 'book_id': 3, 'idea_id': None, 'kind': 'summary',
            'created': '2026-11-03T16:00:00.000001',
        }
        self.text = '  next question\n保留读者的原话 🦊  '
        self.draft = {
            'format': 'bandu-summary-reply-v1', 'text': self.text,
            'parent': 27, 'edit': None, 'parentCreated': self.child['created'],
        }

    def validate(self, draft=None, child=None):
        validate_summary_reply_draft(
            self.draft if draft is None else draft,
            expected_text=self.text,
            child=self.child if child is None else child,
            book_id=3,
        )

    def test_current_stamp_and_explicit_false_or_null_optional_metadata(self):
        for extra in ({}, {'unavailable': False}, {'editCreated': None},
                      {'unavailable': False, 'editCreated': None}):
            with self.subTest(extra=extra):
                self.validate({**self.draft, **extra})

    def test_validation_does_not_rebind_or_modify_personal_input(self):
        original = copy.deepcopy((self.draft, self.child))
        self.validate()
        self.assertEqual((self.draft, self.child), original)

    def test_missing_empty_or_wrong_creation_stamp_is_rejected(self):
        missing = {k: v for k, v in self.draft.items() if k != 'parentCreated'}
        with self.assertRaises(AssertionError):
            self.validate(missing)
        for stamp in (None, '', 'other-created', 27):
            with self.subTest(stamp=stamp), self.assertRaises(AssertionError):
                self.validate({**self.draft, 'parentCreated': stamp})

    def test_reused_integer_id_cannot_borrow_a_new_child_creation(self):
        replaced = {**self.child, 'created': '2026-11-04T00:00:00.000002'}
        with self.assertRaisesRegex(AssertionError, 'creation stamp'):
            self.validate(child=replaced)

    def test_foreign_owner_or_non_summary_or_per_idea_run_is_rejected(self):
        for change in ({'book_id': 4}, {'book_id': True}, {'kind': 'discussion'},
                       {'idea_id': 9}, {'id': True}, {'id': 0}):
            with self.subTest(change=change), self.assertRaises(AssertionError):
                self.validate(child={**self.child, **change})

    def test_child_creation_must_be_present_nonempty_and_bounded(self):
        for stamp in (None, '', '   ', 27, 'x' * 101):
            with self.subTest(stamp=stamp), self.assertRaises(AssertionError):
                self.validate(child={**self.child, 'created': stamp})
        with self.assertRaises(AssertionError):
            self.validate(child={k: v for k, v in self.child.items()
                                 if k != 'book_id'})

    def test_original_root_or_other_branch_or_invalid_parent_is_rejected(self):
        for parent in (12, 28, 0, -1, True, '27', None):
            with self.subTest(parent=parent), self.assertRaises(AssertionError):
                self.validate({**self.draft, 'parent': parent})

    def test_unavailable_and_non_boolean_availability_cannot_pass(self):
        for marker in (True, 1, 0, 'false', None):
            with self.subTest(marker=marker), self.assertRaises(AssertionError):
                self.validate({**self.draft, 'unavailable': marker})

    def test_obsolete_reader_edit_id_or_creation_stamp_is_rejected(self):
        for edit in (17, 0, False, '17'):
            with self.subTest(edit=edit), self.assertRaises(AssertionError):
                self.validate({**self.draft, 'edit': edit})
        for stamp in (self.child['created'], '', 0, False):
            with self.subTest(stamp=stamp), self.assertRaises(AssertionError):
                self.validate({**self.draft, 'editCreated': stamp})

    def test_exact_text_format_and_field_contract_remain_enforced(self):
        for change in ({'text': self.text.strip()}, {'text': ''}, {'text': 1},
                       {'format': 'bandu-idea-reply-v1'}, {'unknown': None}):
            with self.subTest(change=change), self.assertRaises(AssertionError):
                self.validate({**self.draft, **change})
        for field in self.draft:
            with self.subTest(missing=field), self.assertRaises(AssertionError):
                self.validate({k: v for k, v in self.draft.items() if k != field})
        for invalid in (None, [], 'legacy text'):
            with self.subTest(invalid=invalid), self.assertRaises(AssertionError):
                validate_summary_reply_draft(
                    invalid, expected_text=self.text, child=self.child, book_id=3,
                )


if __name__ == '__main__':
    unittest.main()
