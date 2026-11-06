"""Offline parser/qualification regression; no UI, subprocess or application SDK."""
import importlib.util
import argparse
import copy
import io
import json
from pathlib import Path
import sqlite3
import unittest
import uuid
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location('ordinary_perf_v058', Path(__file__).with_name('ordinary_perf_v058.py'))
PERF = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PERF)


class OrdinaryPerfTests(unittest.TestCase):
    def frame(self):
        return {'compositionEnabled': True, 'foregroundAtRequest': True, 'foregroundAtArm': True,
                'foregroundAtCompletion': True, 'visibleNotMinimized': True, 'onScreen': True,
                'cloakedKnown': True, 'windowRectKnown': True, 'extraRegularVsyncFrameRequested': True,
                'notPhotonLatency': True, 'upperBoundIncludesAdditionalRegularFrameAndDwmWait': True,
                'staleInputAtArm': False, 'supersededAfterArm': False,
                'inputMatchesExpectedAction': True, 'inputEligibleForReaderLatency': True,
                'rasterFenceMatched': True, 'targetFrameNumber': 0, 'rasterFenceFrameNumber': 0,
                'rasterFenceArrivalUtcMicros': 1000010, 'evidenceUtcMicros': 1000000,
                'rasterFenceWaitMicros': 10, 'upperBoundIncludesReleaseTimingReportBatchDelay': True,
                'cloaked': 0, 'dwmFlushHresult': 0, 'windowRect': [0, 0, 1280, 800],
                'armRequestedQpc': 100, 'armQpc': 110, 'nextFrameQpc': 120, 'completedQpc': 130,
                'qpcFrequency': 10000000}

    def test_nearest_rank_p95_and_even_median(self):
        result = PERF.distribution(list(range(1, 21)))
        self.assertEqual(result['medianMs'], 10.5)
        self.assertEqual(result['p95Ms'], 19)
        self.assertIsNone(PERF.distribution([])['p95Ms'])

    def test_prefix_does_not_split_astral_utf16(self):
        self.assertEqual(PERF.units('a🦊b'), 4)
        self.assertEqual(PERF.prefix('a🦊b', 2), 'a')
        self.assertEqual(PERF.prefix('a🦊b', 3), 'a🦊')
        self.assertEqual(PERF.prefix('a🦊b', 4), 'a🦊b')

    def test_foreground_wait_is_disclosed_upper_bound_not_invalid(self):
        frame = self.frame()
        frame['foregroundAtRequest'] = False
        self.assertEqual(PERF.frame_issues(frame), [])

    def test_hidden_or_background_endpoint_is_ineligible(self):
        for field in ['foregroundAtArm', 'foregroundAtCompletion', 'visibleNotMinimized', 'onScreen']:
            frame = self.frame()
            frame[field] = False
            self.assertIn(field, PERF.frame_issues(frame))

    def test_exact_raster_fence_required_even_when_native_dwm_endpoint_succeeds(self):
        failures = [
            {'rasterFenceMatched': False}, {'targetFrameNumber': -1},
            {'rasterFenceFrameNumber': 123}, {'rasterFenceArrivalUtcMicros': 0},
            {'rasterFenceWaitMicros': -1}, {'upperBoundIncludesReleaseTimingReportBatchDelay': False},
        ]
        for failure in failures:
            with self.subTest(failure=failure):
                result = self.summarize_fixture(page_overrides=failure)
                self.assertEqual(result['nativePageInput']['samples'], 0)
                self.assertFalse(result['completeMeasurement'])
        for missing in ['rasterFenceMatched', 'targetFrameNumber', 'rasterFenceFrameNumber',
                        'rasterFenceArrivalUtcMicros', 'rasterFenceWaitMicros',
                        'upperBoundIncludesReleaseTimingReportBatchDelay']:
            with self.subTest(missing=missing):
                result = self.summarize_fixture(drop_page_fields=(missing,))
                self.assertEqual(result['nativePageInput']['samples'], 0)

    def test_startup_fence_is_mandatory_and_batch_wait_is_never_subtracted(self):
        result = self.summarize_fixture(startup_overrides={'rasterFenceWaitMicros': 123456})
        self.assertAlmostEqual(result['processStartup']['medianMs'], .14)
        included = result['runs'][0]['includedNativeFrames'][0]
        self.assertEqual(included['rasterFenceWaitMicros'], 123456)
        self.assertTrue(included['upperBoundIncludesReleaseTimingReportBatchDelay'])
        for failure in [{'rasterFenceMatched': False}, {'rasterFenceFrameNumber': 99},
                        {'rasterFenceArrivalUtcMicros': 1}]:
            with self.subTest(failure=failure):
                self.assertEqual(self.summarize_fixture(startup_overrides=failure)['processStartup']['samples'], 0)

    def test_matching_wrong_frame_cannot_replace_requested_framework_target(self):
        result = self.summarize_fixture(page_overrides={'targetFrameNumber': 9, 'rasterFenceFrameNumber': 9})
        self.assertEqual(result['nativePageInput']['samples'], 0)
        self.assertTrue(any('raster target differs from requested framework frame' in row['reasons']
                            for row in result['runs'][0]['excludedNativeFrames']))

    def test_failed_dwm_cloak_or_nonmonotonic_clock_is_ineligible(self):
        for field, value, issue in [('dwmFlushHresult', -1, 'DWM failure or cloak'),
                                    ('cloaked', 1, 'DWM failure or cloak'),
                                    ('nextFrameQpc', 90, 'invalid monotonic native clocks'),
                                    ('qpcFrequency', 0, 'invalid QPC frequency')]:
            frame = self.frame()
            frame[field] = value
            self.assertIn(issue, PERF.frame_issues(frame))

    def test_non_owned_paths_rejected_before_file_open(self):
        for value in ['../reader.sqlite', 'C:/Users/Admin/reader.sqlite', 'originals\\source.txt']:
            with self.assertRaises(ValueError):
                PERF.owned_file(Path('D:/codex-toolchains/benchmarks/bandu-perf-v058-r1'), value)

    def summarize_fixture(self, *, native_error=False, newer_input=False,
                          page_overrides=None, startup_overrides=None, drop_page_fields=(),
                          duplicate_input=False, lifetime_complete=True, bundle_mismatch=False,
                          add_reopen=False, malformed_final=False):
        # In-memory observer parser fixture, explicitly independent of any app
        # run. Mock only file acquisition; use real JSON result calculations.
        root = Path('D:/codex-toolchains/benchmarks/bandu-perf-v058-r1')
        rows = []
        def event(kind, **fields):
            row = {'event': kind, 'sequence': len(rows) + 1, **fields}
            if kind.startswith('framework-') and kind != 'framework-book-open-request':
                row['targetFrameNumber'] = row['sequence']
            rows.append(row)
            return row
        event('dart-observer-open', pid=111)
        event('native-clock-enabled', pid=111, qpcFrequency=1000000, qpc=100,
              utcMicros=1000000, processCreationUtcMicros=999950)
        event('framework-shelf-controls-ready', utcMicros=1000100, evidenceUtcMicros=1000100)
        def native(label, request, base, *, identity=0, message=0, key=0, ranges=None):
            frame = self.frame()
            frame.update({'qpcFrequency': 1000000, 'label': label, 'requestedByEventSequence': request,
                          'armRequestedQpc': base, 'armQpc': base + 10, 'nextFrameQpc': base + 20,
                          'completedQpc': base + 30, 'completedUtcMicros': 1000000 + base + 30 - 100,
                          'inputSequence': identity, 'inputMessage': message, 'inputVirtualKey': key,
                          'inputQpc': base - 50 if identity else 0,
                          'inputUtcMicros': 1000000 + base - 150 if identity else 0,
                          'evidenceUtcMicros': rows[request - 1]['evidenceUtcMicros'],
                          'targetFrameNumber': rows[request - 1]['targetFrameNumber'],
                          'rasterFenceFrameNumber': rows[request - 1]['targetFrameNumber'],
                          'rasterFenceArrivalUtcMicros': rows[request - 1]['evidenceUtcMicros'] + 10,
                          'expectedInputMessage': message, 'expectedVirtualKey': key,
                          'inputEligibleForReaderLatency': bool(identity),
                          'evidence': {'bookId': 1, 'ranges': ranges} if ranges else {}})
            return event('native-dwm-complete', **frame)
        startup = native('shelf-ready', 3, 200)
        startup.update(startup_overrides or {})
        event('native-pointer-down')
        event('native-pointer-up')
        event('framework-reader-visible', bookId=1, ranges=[[0, 100]], latestNativeActionSequence=6,
              utcMicros=1000300, evidenceUtcMicros=1000300)
        native('reader-visible', 7, 400, identity=1, message=513, ranges=[[0, 100]])
        event('native-key-down', key='Page Down')
        event('framework-reader-visible', bookId=1, ranges=[[100, 200]], latestNativeActionSequence=9,
              utcMicros=1000500, evidenceUtcMicros=1000500)
        page = native('reader-visible', 10, 700 if newer_input else 600,
                      identity=2, message=256, key=34, ranges=[[100, 200]])
        if newer_input:
            self.assertGreater(page['inputUtcMicros'], rows[9]['utcMicros'])
        page.update(page_overrides or {})
        for field in drop_page_fields:
            page.pop(field, None)
        if duplicate_input:
            event('native-dwm-complete', **{key: value for key, value in page.items()
                                          if key not in ('event', 'sequence')})
        if add_reopen:
            event('native-pointer-down')
            action = event('native-pointer-up')
            event('framework-book-open-request', bookId=1)
            visible = event('framework-reader-visible', bookId=1, ranges=[[100, 200]],
                            latestNativeActionSequence=action['sequence'],
                            utcMicros=1000800, evidenceUtcMicros=1000800)
            native('reader-visible', visible['sequence'], 900, identity=3,
                   message=513, ranges=[[100, 200]])
        if native_error:
            event('native-dwm-error', label='reader-visible', error='synthetic parser fault')
        event('observer-closed')
        memory = {'workingSetBytes': 1024, 'privateCommitBytes': 2048,
                  'osPeakWorkingSetBytes': 4096, 'osPeakPrivateCommitBytes': 8192}
        memory_row = {'sample': 0, 'phase': 'after-process-exit' if lifetime_complete else 'periodic',
                      'processExitCodeBeforeQuery': 0 if lifetime_complete else None, **memory}
        if malformed_final:
            memory_row['phase'] = 'periodic'
        bundle = {'manifest': 'D:/codex-toolchains/authoring/bandu-build-v058-source/artifacts/parser-bundle.json',
                  'manifestSha256': 'manifest-hash', 'filesSha256': 'bundle-hash',
                  'files': [{'path': 'bandu_reader.exe', 'bytes': 1, 'sha256': 'hash'},
                            {'path': 'data/app.so', 'bytes': 1, 'sha256': 'aot-hash'},
                            {'path': 'flutter_windows.dll', 'bytes': 1, 'sha256': 'engine-hash'}]}
        launch = {'phase': 'measurement', 'status': 'exited', 'exitCode': 0, 'pid': 111,
                  'setupSealSha256': 'hash', 'workloadMarkerSha256': 'hash',
                  'exeSha256': 'hash', 'expectedNormalReleaseSha256': 'hash',
                  'exe': 'D:/codex-toolchains/authoring/bandu-build-v058-source/build/windows/x64/runner/Release/bandu_reader.exe',
                  'releaseBundle': bundle, 'bundleVerifiedAfterExit': True,
                  'externalProcessCreationUtcMicros': 999950,
                  'externalBeforeCreateProcess': {'utcMicros': 999900, 'qpcFrequency': 1000000},
                  'externalAfterCreateProcess': {'utcMicros': 1000000}, 'launchQpc': 90,
                  'samples': 1, 'peaks': memory, 'lifetimePeakCaptureComplete': lifetime_complete,
                  'finalMemorySample': 0 if lifetime_complete else None,
                  'cacheState': 'synthetic parser fixture', 'memoryScope': 'parser-only'}
        connection = sqlite3.connect(':memory:')
        self.addCleanup(connection.close)
        for table in ['api_profiles', 'ai_explanations', 'ai_usage_attempts', 'analysis_jobs']:
            connection.execute('CREATE TABLE ' + table + '(id INTEGER)')
        output = []
        def read(path):
            if path.name.startswith('ordinary-perf-launch-'):
                return launch
            if path.name == 'observations.json':
                return {'format': 'ordinary-perf-ui-observations-v058', 'syntheticOnly': True,
                        'operator': 'Synthetic parser only', 'runs': [{'runId': 'unit01',
                        'reopenInputSequences': [3], 'screenshots': [{'path': 'parser-frame.png', 'sha256': 'hash'}]}]}
            return {'schema': 32, 'syntheticOnly': True, 'releaseBundleManifestSha256': 'manifest-hash',
                    'releaseBundleFilesSha256': 'bundle-hash'}
        with patch.object(PERF, 'owned_root', return_value=root), \
                patch.object(PERF, 'marker', return_value={'sourceUnits': 3000000}), \
                patch.object(PERF, 'canonical', side_effect=lambda p: p), \
                patch.object(PERF, 'owned_file', side_effect=lambda r, name: r / name), \
                patch.object(PERF, 'digest', return_value='hash'), \
                patch.object(PERF, 'json_read', side_effect=read), \
                patch.object(PERF, 'json_lines', side_effect=lambda p: [memory_row] if 'memory-' in p.name else copy.deepcopy(rows)), \
                patch.object(PERF, 'verify_release_bundle', return_value={**bundle, 'filesSha256': 'changed'} if bundle_mismatch else bundle), \
                patch.object(PERF, 'json_write', side_effect=lambda path, value: output.append(value)), \
                patch.object(PERF.sqlite3, 'connect', return_value=connection), \
                patch.object(PERF, 'db_check'), patch('builtins.print'), \
                patch.object(Path, 'open', side_effect=lambda *args, **kwargs: io.BytesIO(b'\x89PNG\r\n\x1a\n')):
            PERF.summarize(argparse.Namespace(root=root, output=root / 'unit-not-written.json', runs=['unit01'],
                                              observations='observations.json' if add_reopen else None))
        return output[0]

    def test_summary_uses_qpc_and_distinct_native_sequence_domain(self):
        result = self.summarize_fixture()
        self.assertEqual(result['processStartup']['samples'], 1)
        self.assertAlmostEqual(result['processStartup']['medianMs'], .14)
        self.assertAlmostEqual(result['osProcessCreationUtcToDwm']['medianMs'], .18)
        self.assertEqual(result['nativePageInput']['samples'], 1)
        self.assertAlmostEqual(result['nativePageInput']['medianMs'], .08)
        self.assertTrue(result['completeMeasurement'])

    def test_native_dwm_error_invalidates_whole_run(self):
        result = self.summarize_fixture(native_error=True)
        self.assertEqual(result['processStartup']['samples'], 0)
        self.assertEqual(result['nativePageInput']['samples'], 0)
        self.assertFalse(result['completeMeasurement'])
        self.assertFalse(result['runs'][0]['aggregateEligible'])
        self.assertIsNone(result['privateCommitSoftTargetMet'])

    def test_queued_newer_input_is_retained_but_excluded(self):
        result = self.summarize_fixture(newer_input=True)
        self.assertEqual(result['nativePageInput']['samples'], 0)
        reasons = [reason for sample in result['runs'][0]['excludedNativeFrames'] for reason in sample['reasons']]
        self.assertIn('queued measurement sampled a newer input than its viewport event', reasons)
        self.assertFalse(result['completeMeasurement'])

    def test_missing_or_failed_native_causal_fields_cannot_qualify_reader_latency(self):
        fields = {'staleInputAtArm': True, 'supersededAfterArm': True,
                  'inputMatchesExpectedAction': False, 'inputEligibleForReaderLatency': False}
        for field, failure in fields.items():
            for missing in (False, True):
                with self.subTest(field=field, missing=missing):
                    result = self.summarize_fixture(
                        page_overrides={} if missing else {field: failure},
                        drop_page_fields=(field,) if missing else ())
                    self.assertEqual(result['nativePageInput']['samples'], 0)
                    self.assertFalse(result['completeMeasurement'])
                    self.assertTrue(any(field in sample['reasons']
                                        for sample in result['runs'][0]['excludedNativeFrames']))

    def test_startup_accepts_input_zero_but_not_stale_or_superseded_endpoints(self):
        self.assertEqual(self.summarize_fixture()['processStartup']['samples'], 1)
        for field in ('staleInputAtArm', 'supersededAfterArm'):
            for failure in (True, None):
                with self.subTest(field=field, value=failure):
                    result = self.summarize_fixture(startup_overrides={field: failure})
                    self.assertEqual(result['processStartup']['samples'], 0)

    def test_native_expected_key_mismatch_is_rejected_even_when_boolean_claims_true(self):
        result = self.summarize_fixture(page_overrides={'expectedVirtualKey': 37})
        self.assertEqual(result['nativePageInput']['samples'], 0)
        reasons = result['runs'][0]['excludedNativeFrames'][0]['reasons']
        self.assertIn('native input differs from expected action fields', reasons)

    def test_a_native_input_is_counted_once(self):
        result = self.summarize_fixture(duplicate_input=True)
        self.assertEqual(result['nativePageInput']['samples'], 1)
        self.assertTrue(any('missing or duplicate actual native input' in sample['reasons']
                            for sample in result['runs'][0]['excludedNativeFrames']))

    def test_explicit_reopen_can_reuse_the_saved_viewport(self):
        result = self.summarize_fixture(add_reopen=True)
        self.assertEqual(result['operatorAttributedReaderReopen']['samples'], 1)
        self.assertTrue(result['completeMeasurement'])

    def test_runner_hash_alone_cannot_accept_changed_complete_bundle(self):
        with self.assertRaisesRegex(ValueError, 'release bundle differs'):
            self.summarize_fixture(bundle_mismatch=True)

    def test_failed_final_memory_read_has_no_soft_target_or_complete_measurement_claim(self):
        result = self.summarize_fixture(lifetime_complete=False)
        self.assertIsNone(result['privateCommitSoftTargetMet'])
        self.assertFalse(result['runs'][0]['lifetimePeakCaptureComplete'])
        self.assertFalse(result['completeMeasurement'])

    def test_final_memory_boolean_requires_post_exit_sample_evidence(self):
        with self.assertRaisesRegex(ValueError, 'explicit successful query after observed process exit'):
            self.summarize_fixture(malformed_final=True)

    def sample_memory_fixture(self, *, final_failure=False, periodic_failure=False,
                              live_failure=False, timeout=False):
        class Process:
            returncode = None
            def poll(self):
                if live_failure or timeout:
                    return None
                self.returncode = 0 if hasattr(self, 'polled') else None
                self.polled = True
                return self.returncode
        process = Process()
        observed_exit_codes = []
        class Native:
            def memory(self):
                observed_exit_codes.append(process.returncode)
                if live_failure or (periodic_failure and len(observed_exit_codes) == 1) or (
                    final_failure and process.returncode is not None
                ):
                    raise ValueError('synthetic memory read failure')
                peak = 90 if process.returncode is not None else 10
                return {'workingSetBytes': peak, 'privateCommitBytes': peak,
                        'osPeakWorkingSetBytes': peak, 'osPeakPrivateCommitBytes': peak}
        details, stream = {}, io.StringIO()
        try:
            with patch.object(PERF.time, 'sleep'), \
                    patch.object(PERF.time, 'monotonic', side_effect=[0, 0, 31] if timeout else None,
                                 return_value=0):
                PERF.sample_process_memory(process, Native(), stream, details, 30)
        except (ValueError, TimeoutError):
            if not (live_failure or timeout):
                raise
        return details, [json.loads(line) for line in stream.getvalue().splitlines()], observed_exit_codes

    def test_exit_between_periodic_query_and_poll_requires_distinct_final_os_peak_query(self):
        details, rows, states = self.sample_memory_fixture()
        self.assertEqual(states, [None, 0])
        self.assertEqual(details['samples'], 2)
        self.assertEqual(details['peaks']['osPeakPrivateCommitBytes'], 90)
        self.assertEqual(rows[-1]['phase'], 'after-process-exit')
        self.assertEqual(rows[-1]['processExitCodeBeforeQuery'], 0)
        self.assertTrue(details['lifetimePeakCaptureComplete'])

    def test_final_query_failure_retains_periodic_peak_without_lifetime_claim(self):
        details, rows, states = self.sample_memory_fixture(final_failure=True)
        self.assertEqual(states, [None, 0])
        self.assertEqual(len(rows), 1)
        self.assertEqual(details['peaks']['osPeakPrivateCommitBytes'], 10)
        self.assertFalse(details['lifetimePeakCaptureComplete'])
        self.assertIn('finalMemoryReadErrorAfterProcessExit', details)

    def test_periodic_query_failure_racing_exit_still_attempts_a_post_exit_query(self):
        details, rows, states = self.sample_memory_fixture(periodic_failure=True)
        self.assertEqual(states, [None, 0])
        self.assertEqual(len(rows), 1)
        self.assertTrue(details['lifetimePeakCaptureComplete'])
        self.assertIn('periodicMemoryReadErrorDuringExit', details)

    def test_live_memory_failure_and_timeout_never_claim_process_exit_or_complete_peak(self):
        for setting in ('live_failure', 'timeout'):
            with self.subTest(setting=setting):
                details, _, states = self.sample_memory_fixture(**{setting: True})
                self.assertEqual(states, [None])
                self.assertFalse(details['lifetimePeakCaptureComplete'])
                self.assertTrue(details['status'].endswith('app-left-running'))

    def bundle_fixture(self):
        root = Path('D:/codex-toolchains/temp/bandu') / ('ordinary-perf-tool-' + uuid.uuid4().hex)
        bundle = root / 'Release'
        bundle.mkdir(parents=True)
        for name, data in [('bandu_reader.exe', b'synthetic runner; never executed'),
                           ('data/app.so', b'synthetic AOT one'),
                           ('flutter_windows.dll', b'synthetic engine'),
                           ('data/flutter_assets/AssetManifest.bin', b'synthetic assets')]:
            file = bundle / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(data)
        files = PERF.bundle_files(bundle)
        value = {'format': 'ordinary-perf-release-bundle-v058', 'ordinaryRelease': True,
                 'bundleRoot': str(bundle), 'files': files, 'filesSha256': PERF.bundle_identity(files)}
        manifest = root / 'bundle.json'
        manifest.write_text(json.dumps(value), encoding='utf-8')
        print('Preserved synthetic bundle fixture:', root)
        return bundle / 'bandu_reader.exe', manifest, value

    def test_full_bundle_hash_detects_aot_change_with_unchanged_runner(self):
        exe, manifest, _ = self.bundle_fixture()
        before_runner = PERF.digest(exe)
        with patch.object(PERF, 'ordinary_exe', return_value=exe), \
                patch.object(PERF, 'bundle_manifest_path', return_value=manifest):
            self.assertTrue(PERF.verify_release_bundle(exe, manifest)['filesSha256'])
            (exe.parent / 'data/app.so').write_bytes(b'synthetic AOT two')
            self.assertEqual(PERF.digest(exe), before_runner)
            with self.assertRaisesRegex(ValueError, 'extra/missing files, size or SHA'):
                PERF.verify_release_bundle(exe, manifest)

    def test_bundle_exact_inventory_rejects_extra_file(self):
        exe, manifest, _ = self.bundle_fixture()
        (exe.parent / 'extra.dll').write_bytes(b'synthetic extra')
        with patch.object(PERF, 'ordinary_exe', return_value=exe), \
                patch.object(PERF, 'bundle_manifest_path', return_value=manifest):
            with self.assertRaisesRegex(ValueError, 'extra/missing files, size or SHA'):
                PERF.verify_release_bundle(exe, manifest)

    def test_manifest_missing_aot_duplicate_case_and_traversal_are_rejected(self):
        _, _, value = self.bundle_fixture()
        for mode in ('missing-aot', 'case-alias', 'traversal'):
            with self.subTest(mode=mode):
                modified = copy.deepcopy(value)
                if mode == 'missing-aot':
                    modified['files'] = [row for row in modified['files'] if row['path'] != 'data/app.so']
                elif mode == 'case-alias':
                    modified['files'].append({**modified['files'][1], 'path': 'DATA/app.so'})
                else:
                    modified['files'][0]['path'] = '../runner.exe'
                modified['files'].sort(key=lambda row: row['path'].casefold())
                modified['filesSha256'] = PERF.bundle_identity(modified['files'])
                with self.assertRaises(ValueError):
                    PERF.validate_bundle_manifest(modified)

    def test_only_owned_normal_release_paths_are_accepted(self):
        base = 'D:/codex-toolchains/authoring/bandu-build-v058-source'
        with patch.object(PERF, 'canonical', side_effect=lambda path: path), \
                patch.object(Path, 'is_file', return_value=True):
            PERF.ordinary_exe(Path(base + '/build/windows/x64/runner/Release/bandu_reader.exe'))
            for path in [base + '/build/windows/x64/runner/Profile/bandu_reader.exe',
                         'C:/Users/Admin/bandu_reader.exe',
                         'D:/codex-toolchains/authoring/bandu-build-v057-source/build/windows/x64/runner/Release/bandu_reader.exe']:
                with self.subTest(path=path), self.assertRaises(ValueError):
                    PERF.ordinary_exe(Path(path))


if __name__ == '__main__':
    unittest.main()
