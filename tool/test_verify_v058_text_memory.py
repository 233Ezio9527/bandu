import copy
import unittest

from verify_v058_text_memory import audit_cycle, expected_phases


def valid_cycle(cycle):
    experience = {'autoEnabled': False, 'delaySeconds': 10, 'newContent': 100,
                  'panelSide': 'auto', 'panelFraction': .27, 'panelExpanded': True,
                  'toolbarCollapsed': False, 'toolbarX': 1, 'toolbarY': 1,
                  'chromeHidden': False, 'readingMode': 'scroll', 'pageAnimation': 'none',
                  'tapToTurn': True, 'swipeToTurn': True, 'volumePageTurns': False}
    names = ['panel-collapsed', 'panel-expanded', 'toolbar-collapsed',
             'toolbar-expanded', 'chrome-hidden', 'chrome-restored']
    if cycle in [0, 29]:
        names += ['night-theme', 'original-theme-restored', 'native-preview-cancelled', 'cover-crop-closed']
    steps, phases = [], {}
    for index, name in enumerate(names):
        settings = dict(experience)
        if name == 'panel-collapsed':
            settings['panelExpanded'] = False
        if name == 'toolbar-collapsed':
            settings['toolbarCollapsed'] = True
        if name == 'chrome-hidden':
            settings['chromeHidden'] = True
        steps.append({'name': name, 'readerStateRetained': True, 'savedOffset': 0,
                      'experience': settings, 'utcMs': 1700000000000 + index * 2000 + 20})
        phases[f'v1-{cycle}-{name}'] = {'utcMs': 1700000000000 + index * 2000}
    metadata = {'books': 10000, 'explanations': 1000, 'history_characters': 4068000,
                'usage_rows': 0, 'quotes': 0, 'ideas': 0}
    result = {'verified': True, 'synthetic': True, 'cycle': cycle, 'cycles': 30, 'sourceBookId': 1,
              'forcedGc': False, 'globalImageCacheCleared': False,
              'sourcePositionBefore': 0, 'sourcePositionAfter': 0, 'sourcePositionDelta': 0,
              'newUsageAttempts': 0, 'mountedImportReviewDialogsAfter': 0, 'mountedCoverCropDialogsAfter': 0,
              'metadataBefore': dict(metadata), 'metadataAfter': dict(metadata), 'steps': steps}
    if cycle in [0, 29]:
        result.update(nightPanelArgb=0xff22262a, nativePdfPreviewCancelled=True,
                      nativePdfPreviewPublishedBook=False, coverPreviewImageDisposeCalled=True,
                      coverCrop={'confirmed': True, 'savedAsBookCover': False, 'zoom': 1.5,
                                 'previewWidth': 1024, 'previewHeight': 768,
                                 'normalizedRect': [1/3, 1/6, 1/3, 2/3]})
    return result, phases


class TextMemoryAuditTests(unittest.TestCase):
    def test_passes_complete_first_middle_last_ui_records(self):
        for cycle in [0, 14, 29]:
            report, phases = valid_cycle(cycle)
            audit_cycle(cycle, report, phases)

    def test_verified_flag_cannot_hide_reader_replacement_offset_drift_or_wrong_toggle(self):
        for field, value in [('readerStateRetained', False), ('savedOffset', 1),
                             ('experience', {'panelExpanded': True})]:
            report, phases = valid_cycle(14)
            report['steps'][0][field] = value
            with self.assertRaises(AssertionError):
                audit_cycle(14, report, phases)

    def test_equal_before_after_counts_do_not_allow_new_books_or_history_mutation(self):
        for field, value in [('books', 10001), ('history_characters', 4067999), ('usage_rows', 1)]:
            report, phases = valid_cycle(0)
            report['metadataBefore'][field] = report['metadataAfter'][field] = value
            with self.assertRaises(AssertionError):
                audit_cycle(0, report, phases)

    def test_theme_and_crop_disposal_geometry_are_required_even_when_verified(self):
        for mutation in [lambda report: report.update(coverPreviewImageDisposeCalled=False),
                         lambda report: report.update(nativePdfPreviewPublishedBook=True),
                         lambda report: report.update(nightPanelArgb=0xffffffff),
                         lambda report: report['coverCrop'].update(normalizedRect=[0, 0, 1, 1])]:
            report, phases = valid_cycle(29)
            mutation(report)
            with self.assertRaises(AssertionError):
                audit_cycle(29, report, phases)

    def test_missing_step_and_stale_timestamp_do_not_count_as_complete_ui_cycle(self):
        report, phases = valid_cycle(0)
        short = copy.deepcopy(report)
        short['steps'].pop()
        with self.assertRaises(AssertionError):
            audit_cycle(0, short, phases)
        report['steps'][0]['utcMs'] += 10000
        with self.assertRaises(AssertionError):
            audit_cycle(0, report, phases)

    def test_expected_workload_has_30_opens_90_jumps_3_real_tails_and_353_unique_phases(self):
        phases = expected_phases()
        self.assertEqual(len(phases), 353)
        self.assertEqual(len(set(phases)), 353)
        self.assertEqual(sum(name.startswith('reader-open-') for name in phases), 30)
        self.assertEqual(sum(name.startswith('reader-') and not name.startswith('reader-open-') for name in phases), 90)
        self.assertEqual([name for name in phases if name.startswith('history-scrolled-tail-')],
                         ['history-scrolled-tail-0', 'history-scrolled-tail-14', 'history-scrolled-tail-29'])
        self.assertEqual(phases[0], 'shelf-start')
        self.assertEqual(phases[-1], 'shelf-idle')


if __name__ == '__main__':
    unittest.main()
