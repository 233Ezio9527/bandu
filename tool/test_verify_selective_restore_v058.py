"""Pure raw-memory guards, composing the real shared sealed-launch verifier.

These small fabricated CSV/stage fixtures are not App or OS execution evidence.
"""
import copy
import csv
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import verify_selective_restore_v058 as audit
import test_sealed_memory_launch as launch_fixtures


class RestoreMemoryGuards(unittest.TestCase):
    def setUp(self):
        self.fixture = launch_fixtures.SealedLaunchTests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.root = self.fixture.root
        self.sealed = self.fixture.sealed_path
        self.base = 1700000000000
        self.inputs = {'synthetic': True, 'selectiveRestoreOnly': True, 'cycles': 4, 'realRequests': 0}
        self.phases = [dict(name=name, ms=1000 + n * 2000, utcMs=self.base + 1400 + n * 2000,
                            rssMiB=100., peakRssMiB=110., mountedElements=300, readerSurfaces=1)
                       for n, name in enumerate(audit.expected_phases())]
        self.report = {'input': copy.deepcopy(self.inputs), 'verified': True,
                       'selectiveRestoreVerified': True, 'libraryClosedBeforeReport': True,
                       'historyMarkdownVerified': False, 'contentCleanupVerified': False,
                       'attemptedRequests': 0, 'realNetworkRequests': 0, 'textWorkflowRevision': None,
                       'screenshotsCaptured': False, 'rendererArgument': 'platform default',
                       'peakRssMiB': 120., 'phases': self.phases}
        self.probe = {'verified': True, 'archiveSha256': 'a' * 64, 'cycles': [
            {'cycle': n, 'elapsedMs': 3500, 'archiveSha256': 'a' * 64} for n in range(4)]}
        self.summary = {'pid': 4321, 'samples': 251, 'report': str(self.root / 'report.json'),
                        'observedChildren': 0, 'childCheckIntervalMs': 2000, 'windowStyle': 'Hidden',
                        'textWorkflowRevision': None, 'arguments': [f'--library="{self.root}"', '--no-screenshots'],
                        'requestedEngine': 'default', 'peakWorkingSetMiB': 100., 'peakPrivateCommitMiB': 90.,
                        'osPeakWorkingSetMiB': 130., 'osPeakPrivateCommitMiB': 110., 'launchProvenance': self.fixture.launch}
        self.rows = [dict(pid=4321, ms=n * 200, utcMs=self.base + n * 200,
                          workingSetBytes=100 * 1048576, privateCommitBytes=90 * 1048576,
                          osPeakWorkingSetBytes=130 * 1048576, osPeakPrivateCommitBytes=110 * 1048576,
                          observedChildren=0) for n in range(251)]
        self.columns = list(self.rows[0])
        marker = self.root / 'memory-probe-input.json'
        marker.write_text(json.dumps(self.inputs), encoding='utf-8')
        marker_sha = audit.digest(marker)
        self.fixture.seal['markerSha256'] = marker_sha
        self.fixture.seal['measurementInputs'][0]['sha256'] = marker_sha
        (self.root / self.fixture.seal['measurementInputs'][0]['preserved']).write_bytes(marker.read_bytes())
        self.sealed.write_text(json.dumps(self.fixture.seal), encoding='utf-8')
        self.fixture.launch.update(processId=4321, prelaunchUtcMs=self.base - 1000,
            processObservedUtcMs=self.base, completedUtcMs=self.base + 60000,
            sealedManifestSha256=audit.digest(self.sealed), sealedManifestSha256After=audit.digest(self.sealed),
            measurementInputsBefore={str(marker): marker_sha}, measurementInputsAfter={str(marker): marker_sha})
        self.fixture.write_raw()
        self.start = audit.load(self.fixture.raw_path)
        self.summary['launchProvenance'] = self.fixture.launch
        self.launch = self.fixture.launch

    def check(self):
        values = {'report.json': self.report, 'selective-restore-probe.json': self.probe,
                  'memory-probe-input.json': self.inputs, 'process-summary.json': self.summary,
                  'stage.json': self.phases[-1], 'launch-provenance.json': self.start}
        for name, value in values.items():
            (self.root / name).write_text(json.dumps(value), encoding='utf-8')
        with (self.root / 'process-memory.csv').open('w', encoding='utf-8', newline='') as stream:
            writer = csv.DictWriter(stream, fieldnames=self.columns, extrasaction='ignore')
            writer.writeheader()
            writer.writerows(self.rows)
        # The bundle is a small explicitly synthetic fixture; no executable is
        # launched. The real common verifier rehashes files and launch records.
        with patch.object(audit, 'verify_sealed_launch', wraps=audit.verify_sealed_launch) as verify:
            result = audit.audit_memory(self.root, self.report, self.probe, self.inputs, self.sealed)
            verify.assert_called_once_with(self.summary, self.sealed, self.root, 'lib/full_app_diagnostics_main.dart')
            return result

    def rejected(self):
        with self.assertRaises(AssertionError):
            self.check()

    def test_all_raw_fields_and_21_phase_brackets_positive(self):
        result = self.check()
        self.assertEqual(result['samples'], 251)
        self.assertEqual(result['maximumSampleGapMs'], 200)
        self.assertEqual(len(result['rawPhaseCoverage']), 21)
        self.assertEqual(result['postLastSampleSealVerificationMs'], 10000)
        self.assertEqual(result['osPeakWorkingSetMiB'], 130.)

    def test_wrong_csv_pid_even_with_verified_flags_rejected(self):
        self.rows[4]['pid'] = 999
        self.summary['verified'] = True
        self.rejected()

    def test_missing_raw_pid_column_rejected(self):
        self.columns.remove('pid')
        self.rejected()

    def test_elapsed_reorder_rejected(self):
        self.rows[4]['ms'] = self.rows[3]['ms']
        self.rejected()

    def test_utc_reorder_rejected(self):
        self.rows[4]['utcMs'] = self.rows[3]['utcMs'] - 1
        self.rejected()

    def test_sampler_clock_jump_rejected(self):
        for row in self.rows[100:]:
            row['utcMs'] += 500
        self.rejected()

    def test_sample_gap_rejected(self):
        del self.rows[20:30]
        self.summary['samples'] = len(self.rows)
        self.rejected()

    def test_noninteger_memory_cell_rejected(self):
        self.rows[4]['workingSetBytes'] = 'NaN'
        self.rejected()

    def test_child_process_sample_rejected(self):
        self.rows[4]['observedChildren'] = 1
        self.rejected()

    def test_each_of_four_peak_mismatches_rejected(self):
        for name in ['peakWorkingSetMiB', 'peakPrivateCommitMiB', 'osPeakWorkingSetMiB', 'osPeakPrivateCommitMiB']:
            with self.subTest(metric=name):
                self.summary[name] += 1
                self.rejected()
                self.summary[name] -= 1

    def test_lifetime_peak_counter_decrease_rejected(self):
        self.rows[4]['osPeakWorkingSetBytes'] -= 1048576
        self.rejected()

    def test_current_memory_above_lifetime_peak_rejected(self):
        self.rows[4]['privateCommitBytes'] = 111 * 1048576
        self.rejected()

    def test_incomplete_phase_list_rejected(self):
        del self.phases[5]
        self.rejected()

    def test_phase_reorder_rejected(self):
        self.phases[5], self.phases[6] = self.phases[6], self.phases[5]
        self.rejected()

    def test_phase_clock_jump_rejected(self):
        for p in self.phases[8:]:
            p['utcMs'] += 500
        self.rejected()

    def test_phases_outside_actual_sampled_interval_rejected(self):
        self.rows = self.rows[:150]
        self.summary['samples'] = len(self.rows)
        self.rejected()

    def test_phase_rss_above_process_lifetime_peak_rejected(self):
        self.phases[5]['peakRssMiB'] = 140.
        self.rejected()

    def test_stage_report_mismatch_rejected(self):
        original = self.phases[-1]
        self.phases[-1] = {**original, 'name': 'fake-complete'}
        self.rejected()

    def test_report_marker_mismatch_rejected(self):
        self.report['input']['cycles'] = 30
        self.rejected()

    def test_cycle_stopwatch_inconsistent_with_raw_phases_rejected(self):
        self.probe['cycles'][0]['elapsedMs'] = 100
        self.rejected()

    def test_initial_process_snapshot_cannot_be_replaced_by_final_summary(self):
        self.start['processId'] = 999
        self.rejected()

    def test_initial_snapshot_after_fields_cannot_be_overwritten(self):
        self.start['completedUtcMs'] = self.launch['completedUtcMs']
        self.rejected()

    def test_sample_after_launch_completed_rejected(self):
        self.launch['completedUtcMs'] = self.base + 1000
        self.rejected()

    def test_wrong_report_path_rejected(self):
        self.summary['report'] = str(self.root / 'other-report.json')
        self.rejected()

    def test_renderer_and_screenshot_arguments_must_match_report(self):
        self.summary['arguments'].append('--renderer=skia')
        self.rejected()

    def test_existing_audit_output_is_never_overwritten_or_reexecuted(self):
        artifacts = Path(audit.__file__).resolve().parent.parent / 'artifacts'
        with tempfile.NamedTemporaryFile(prefix='restore-append-guard-', suffix='.json', dir=artifacts, delete=False) as file:
            file.write(b'owned unit evidence must remain unchanged')
            output = Path(file.name)
        try:
            argv = ['verify_selective_restore_v058.py', '--memory-root', str(self.root),
                    '--sealed', str(self.sealed), '--output', str(output)]
            with patch('sys.argv', argv), patch.object(audit, 'audit') as operation:
                with self.assertRaises(AssertionError):
                    audit.main()
                operation.assert_not_called()
            self.assertEqual(output.read_bytes(), b'owned unit evidence must remain unchanged')
        finally:
            output.unlink()


if __name__ == '__main__':
    unittest.main()
