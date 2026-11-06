"""Adversarial offline qualification tests; no UI or application subprocess."""
import copy
import unittest

import ordinary_cadence_v058 as cadence


class CadenceTests(unittest.TestCase):
    def events(self):
        native = []
        for when, kind in [(90000, 'state'), (99000, 'input'), (110000, 'state'),
                           (130000, 'state'), (150000, 'state'), (1600000, 'state')]:
            native.append({'kind': kind, 'sequence': len(native) + 1,
                'qpc': when, 'utcMicros': when, 'foreground': True,
                'visibleNotMinimized': True, 'onScreen': True, 'cloakedKnown': True,
                'cloaked': 0, 'cause': 'periodic20ms', 'message': 0x20a})
        events = [
            {'event': 'dart-observer-open', 'mode': 'cadence'},
            {'event': 'reader-scroll-start', 'scrollId': 1, 'bookId': 1,
             'frameNumber': 10, 'sessionMicros': 100000, 'utcMicros': 100000,
             'continuousReaderAncestor': True},
            *[{'event': 'natural-frame', 'frameNumber': number, 'systemVsyncStartMicros': time,
               'utcMicros': time + 2, 'noFrameRequestedByObserver': True}
              for number, time in [(10, 100000), (11, 120000)]],
            {'event': 'reader-scroll-end', 'scrollId': 1, 'bookId': 1,
             'frameNumber': 11, 'sessionMicros': 140000, 'utcMicros': 140000,
             'continuousReaderAncestor': True},
            # Late timings are joined by frameID; arrival is not an FPS clock.
            *[{'event': 'frame-timing', 'frameNumber': number, 'vsyncStartMicros': time,
               'rasterFinishMicros': time + 1000, 'buildMicros': 200,
               'rasterMicros': 800, 'totalSpanMicros': 1000, 'utcMicros': 1500000}
              for number, time in [(10, 100000), (11, 120000)]],
            {'event': 'native-cadence', 'events': native, 'utcMicros': 1600000,
             'droppedNativeEvents': 0, 'foregroundEventHookKnown': True, 'qpcFrequency': 1000000},
        ]
        return self.resequence(events)

    @staticmethod
    def resequence(events):
        for i, row in enumerate(events, 1):
            row['sequence'] = i
        return events

    def result(self, events=None, reviewed=None):
        return cadence.audit(events or self.events(), {1} if reviewed is None else reviewed)

    def test_late_batches_exact_id_join_and_duration_include_stalls(self):
        result = self.result()
        self.assertTrue(result['qualifiedPassiveRasterPopulation'], result['errors'])
        self.assertEqual(result['totalQualifiedActiveSeconds'], .04)
        self.assertEqual(result['pooledRasterFrameObservationsPerActiveSecond'], 50)
        self.assertFalse(result['displayedFpsMeasured'])
        self.assertEqual(result['allMotionTrials'][0]['rasterIntervalProductionRate'], 50)

    def test_missing_or_wrong_raster_frame_is_not_substituted_by_nearest(self):
        for change in ('remove', 'number', 'vsync'):
            events = self.events()
            timing = next(row for row in events if row['event'] == 'frame-timing')
            if change == 'remove':
                events.remove(timing)
            elif change == 'number':
                timing['frameNumber'] = 12
            else:
                timing['vsyncStartMicros'] += 1
            result = self.result(self.resequence(events))
            self.assertFalse(result['qualifiedPassiveRasterPopulation'])

    def test_duplicate_frames_and_dart_log_holes_fail(self):
        events = self.events()
        events.append(copy.deepcopy(events[2]))
        self.assertIn('duplicate-natural-frame-id', self.result(self.resequence(events))['errors'])
        events = self.events()
        events[3]['sequence'] += 1
        self.assertIn('dart-log-missing-duplicate-or-out-of-order-event', self.result(events)['errors'])

    def test_dwm_extra_frame_or_network_cannot_contaminate_cadence(self):
        for kind in ('native-dwm-complete', 'target-frame-raster-fence', 'blocked-network-attempt'):
            events = self.events() + [{'event': kind}]
            self.assertFalse(self.result(self.resequence(events))['qualifiedPassiveRasterPopulation'])

    def test_native_drop_missing_hook_and_sequence_hole_fail(self):
        for field, value in [('droppedNativeEvents', 1), ('foregroundEventHookKnown', False)]:
            events = self.events()
            events[-1][field] = value
            self.assertFalse(self.result(events)['qualifiedPassiveRasterPopulation'])
        events = self.events()
        events[-1]['events'][1]['sequence'] += 1
        self.assertFalse(self.result(events)['qualifiedPassiveRasterPopulation'])

    def test_all_background_or_cloaked_states_exclude_trial(self):
        for field, value in [('foreground', False), ('visibleNotMinimized', False),
                             ('cloakedKnown', False), ('cloaked', 1)]:
            events = self.events()
            events[-1]['events'][2][field] = value
            result = self.result(events)
            self.assertFalse(result['qualifiedPassiveRasterPopulation'])
            self.assertIn('foreground-visibility-cloak-qualification-failed', result['allMotionTrials'][0]['issues'])

    def test_no_input_no_operator_review_and_drain_short_are_retained(self):
        events = self.events()
        events[-1]['events'][1]['message'] = 0
        self.assertIn('no-real-native-input-near-motion', self.result(events)['allMotionTrials'][0]['issues'])
        self.assertEqual(len(self.result(reviewed=set())['allMotionTrials']), 1)
        self.assertFalse(self.result(reviewed=set())['qualifiedPassiveRasterPopulation'])
        events = self.events()
        events[-1]['utcMicros'] = 500000
        self.assertIn('less-than1200ms-passive-drain-after-motion', self.result(events)['allMotionTrials'][0]['issues'])

    def test_native_clock_jump_invalidates_population(self):
        events = self.events()
        events[-1]['events'][2]['qpc'] += 15000
        self.assertIn('native-utc-qpc-clock-drift-over10ms', self.result(events)['errors'])

    def test_pre_input_old_frame_not_in_motion_denominator(self):
        events = self.events()
        events[2]['utcMicros'] = 99999
        result = self.result(events)
        self.assertEqual(result['allMotionTrials'][0]['naturalFrameIds'], [11])
        self.assertEqual(result['pooledRasterFrameObservationsPerActiveSecond'], 25)

    def test_zero_cpu_ticks_retained_and_cycles_not_turned_into_time(self):
        snapshot = {'threadId': 1, 'cyclesKnown': True, 'threadTimesKnown': True,
                    'cycles': 100, 'kernel100ns': 10, 'user100ns': 10}
        raw = {'kind': 'source-end-probe', 'before': snapshot, 'after': dict(snapshot, cycles=105),
               'sameThread': True, 'wallMicrosIncludingCounterSnapshots': 4, 'outcome': 'false'}
        result = cadence.counter_sample(raw)
        self.assertTrue(result['qualified'])
        self.assertEqual(result['threadCpu100nsDelta'], 0)
        self.assertEqual(result['cyclesDelta'], 5)
        self.assertNotIn('cyclesMicroseconds', result)

    def test_thread_changed_unknown_counter_or_regression_rejects_cpu(self):
        before = {'threadId': 1, 'cyclesKnown': True, 'threadTimesKnown': True,
                  'cycles': 100, 'kernel100ns': 10, 'user100ns': 10}
        for patch in ({'threadId': 2}, {'cyclesKnown': False}, {'cycles': 99}, {'user100ns': 9}):
            row = {'before': before, 'after': dict(before, **patch), 'sameThread': True,
                   'wallMicrosIncludingCounterSnapshots': 1}
            self.assertFalse(cadence.counter_sample(row)['qualified'])


if __name__ == '__main__':
    unittest.main()
