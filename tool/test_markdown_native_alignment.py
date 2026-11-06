import copy
import unittest

from verify_v058_native import markdown_table_alignment


class MarkdownNativeAlignmentTests(unittest.TestCase):
    def test_streamed_header_uses_the_full_confirmed_separator_without_rewriting_prior_metadata(self):
        expected = ['left', 'center', 'right'] + ['left'] * 7
        rows = [dict(kind='tableRow', tableId=101, row=0, header=True,
                     confirmed=False, alignments=[]),
                dict(kind='tableSeparator', tableId=101, row=0, header=False,
                     confirmed=True, alignments=list(expected)),
                dict(kind='tableRow', tableId=101, row=1, header=False,
                     confirmed=True, alignments=list(expected))]
        markdown_table_alignment(rows, 101)
        for change in ('missing-separator', 'wrong-column', 'wrong-table', 'unconfirmed-separator',
                       'header-with-false-alignment', 'wrong-body-alignment', 'unconfirmed-body'):
            broken = copy.deepcopy(rows)
            if change == 'missing-separator':
                broken.pop(1)
            elif change == 'wrong-column':
                broken[1]['alignments'][1] = 'left'
            elif change == 'wrong-table':
                broken[1]['tableId'] = 202
            elif change == 'unconfirmed-separator':
                broken[1]['confirmed'] = False
            elif change == 'header-with-false-alignment':
                broken[0]['alignments'] = ['left'] * 10
            elif change == 'wrong-body-alignment':
                broken[2]['alignments'][2] = 'left'
            else:
                broken[2]['confirmed'] = False
            with self.subTest(change=change), self.assertRaises(ValueError):
                markdown_table_alignment(broken, 101)


if __name__ == '__main__':
    unittest.main()
