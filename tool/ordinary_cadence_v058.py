"""Audit passive ordinary-release motion/counter evidence; never synthesizes input.

Rasterized natural-frame production is NOT displayed FPS. Native foreground
states are a20ms/event-observed timeline, not a physical visibility detector.
All short/unreviewed/failed trials and zero-resolution CPU samples are retained.
"""
import argparse
from collections import Counter, defaultdict
import json
import math
from pathlib import Path
import statistics

import ordinary_perf_v058 as base


def stats(values):
    return {'count': len(values), 'median': statistics.median(values) if values else None,
            'p95': sorted(values)[max(0, math.ceil(len(values) * .95) - 1)] if values else None,
            'maximum': max(values) if values else None}


def counter_sample(event):
    issues = []
    before, after = event.get('before'), event.get('after')
    if not isinstance(before, dict) or not isinstance(after, dict):
        return {'qualified': False, 'issues': ['missing-counter-snapshots'], 'raw': event}
    if event.get('sameThread') is not True or before.get('threadId') != after.get('threadId'):
        issues.append('thread-changed-or-unknown')
    result = {'raw': event}
    for flag, fields in [('cyclesKnown', ['cycles']), ('threadTimesKnown', ['kernel100ns', 'user100ns'])]:
        for field in fields:
            a, b = before.get(field), after.get(field)
            if before.get(flag) is not True or after.get(flag) is not True or \
                    type(a) is not int or type(b) is not int or b < a:
                issues.append(f'{field}-unknown-or-regressed')
                result[field + 'Delta'] = None
            else:
                result[field + 'Delta'] = b - a
    wall = event.get('wallMicrosIncludingCounterSnapshots')
    if type(wall) is not int or wall < 0:
        issues.append('invalid-wall-time')
    result.update({'qualified': not issues, 'issues': issues, 'wallMicros': wall})
    result['threadCpu100nsDelta'] = (result['kernel100nsDelta'] + result['user100nsDelta']) \
        if result.get('kernel100nsDelta') is not None and result.get('user100nsDelta') is not None else None
    return result


def audit(events, reviewed_ids):
    """Pure qualification core. Caller independently verifies bundle/input/UI files."""
    errors = []
    def fail(condition, message):
        if not condition:
            errors.append(message)
    fail(bool(events) and [e.get('sequence') for e in events] == list(range(1, len(events) + 1)),
         'dart-log-missing-duplicate-or-out-of-order-event')
    opened = [e for e in events if e.get('event') == 'dart-observer-open']
    fail(len(opened) == 1 and opened[0].get('mode') in ('cadence', 'boundary'), 'passive-mode-not-proven')
    fail(len(events) < 65535, 'dart-log-cap-reached')
    fail(not any(e.get('event') in ('native-dwm-complete', 'native-dwm-error', 'target-frame-raster-fence',
                                  'native-cadence-error', 'blocked-network-attempt') for e in events),
         'observer-induced-frame-or-native-error-or-network-attempt')
    fail(all(e.get('discardedEvents', 0) == 0 for e in events), 'discarded-dart-events')
    packets = [e for e in events if e.get('event') == 'native-cadence']
    fail(bool(packets) and all(e.get('droppedNativeEvents') == 0 and
         e.get('foregroundEventHookKnown') is True for e in packets), 'native-timeline-loss-or-hook-unknown')
    native = [row for packet in packets for row in packet.get('events', [])]
    frequencies = {packet.get('qpcFrequency') for packet in packets}
    fail(len(frequencies) == 1 and all(type(value) is int and value > 0 for value in frequencies),
         'native-qpc-frequency-missing-or-changed')
    fail(bool(native) and [e.get('sequence') for e in native] == list(range(1, len(native) + 1)),
         'native-timeline-missing-duplicate-or-out-of-order-event')
    fail(all(b['qpc'] >= a['qpc'] and b['utcMicros'] >= a['utcMicros'] for a, b in zip(native, native[1:])),
         'native-clock-regression')
    if native and len(frequencies) == 1 and type(next(iter(frequencies))) is int and next(iter(frequencies)) > 0:
        frequency = next(iter(frequencies))
        fail(all(abs((row['qpc'] - native[0]['qpc']) * 1e6 / frequency -
                     (row['utcMicros'] - native[0]['utcMicros'])) <= 10000 for row in native),
             'native-utc-qpc-clock-drift-over10ms')
    states = [e for e in native if e.get('kind') == 'state']
    input_rows = [e for e in native if e.get('kind') == 'input']
    natural_list = [e for e in events if e.get('event') == 'natural-frame']
    timing_list = [e for e in events if e.get('event') == 'frame-timing']
    natural = {e['frameNumber']: e for e in natural_list}
    timings = {e['frameNumber']: e for e in timing_list}
    fail(len(natural) == len(natural_list), 'duplicate-natural-frame-id')
    fail(len(timings) == len(timing_list), 'duplicate-raster-timing-id')
    fail(all(e.get('noFrameRequestedByObserver') is True for e in natural_list), 'natural-frame-origin-unknown')
    missing = sorted(set(natural) - set(timings))
    unmatched = sorted(set(timings) - set(natural))
    # Missing trailing timing reports invalidate complete-population claims. Raw
    # already-qualified interval metrics remain visible but are not PASS evidence.
    fail(not missing, 'natural-frame-raster-report-missing')
    fail(all(n['systemVsyncStartMicros'] == timings[f]['vsyncStartMicros']
             for f, n in natural.items() if f in timings), 'exact-frame-id-vsync-mismatch')
    starts = [e for e in events if e.get('event') == 'reader-scroll-start']
    ends = defaultdict(list)
    for e in events:
        if e.get('event') == 'reader-scroll-end':
            ends[e.get('scrollId')].append(e)
    trials = []
    accepted_frame_ids = set()
    accepted_duration = 0
    for start in starts:
        issues = []
        scroll = start.get('scrollId')
        end_list = ends[scroll]
        result = {'scrollId': scroll, 'start': start, 'issues': issues}
        trials.append(result)
        if len(end_list) != 1:
            issues.append('missing-or-duplicate-scroll-end')
            result['qualified'] = False
            continue
        end = end_list[0]
        result['end'] = end
        duration = end['sessionMicros'] - start['sessionMicros']
        result['activeDurationMicros'] = duration
        if duration <= 0:
            issues.append('nonpositive-active-duration')
        if scroll not in reviewed_ids:
            issues.append('not-verified-as-real-original-reader-input-by-operator')
        if start.get('bookId') != 1 or end.get('bookId') != 1 or \
                start.get('continuousReaderAncestor') is not True or end.get('continuousReaderAncestor') is not True:
            issues.append('original-reader-identity-unknown')
        first, last = start['utcMicros'], end['utcMicros']
        preceding = [s for s in states if s['utcMicros'] <= first]
        following = [s for s in states if s['utcMicros'] >= last]
        if not preceding or not following:
            issues.append('foreground-state-not-bracketed')
            state_window = []
        else:
            state_window = [s for s in states if preceding[-1]['sequence'] <= s['sequence'] <= following[0]['sequence']]
            if max([b['utcMicros'] - a['utcMicros'] for a, b in zip(state_window, state_window[1:])] or [0]) > 100000:
                issues.append('foreground-state-observation-gap-over100ms')
            if any(s.get('foreground') is not True or s.get('visibleNotMinimized') is not True or
                   s.get('onScreen') is not True or s.get('cloakedKnown') is not True or s.get('cloaked') != 0
                   for s in state_window):
                issues.append('foreground-visibility-cloak-qualification-failed')
            if any(s.get('cause') == 'foreground-event' and
                   ((s.get('callbackTickMs', 0) - s.get('eventTimeMs', 0)) & 0xffffffff) > 100
                   for s in state_window):
                issues.append('foreground-event-delivery-over100ms')
        observed_input = [i for i in input_rows if first - 500000 <= i['utcMicros'] <= last
                          and i.get('foreground') is True and
                          i.get('message') in (0x100, 0x201, 0x202, 0x200, 0x20a, 0x20e)]
        if not observed_input:
            issues.append('no-real-native-input-near-motion')
        if not packets or packets[-1]['utcMicros'] < last + 1200000:
            issues.append('less-than1200ms-passive-drain-after-motion')
        members = sorted(f for f, n in natural.items() if start['frameNumber'] <= f <= end['frameNumber']
                         and n['utcMicros'] >= first)
        if not members:
            issues.append('no-natural-motion-frames')
        if any(f not in timings for f in members):
            issues.append('motion-frame-raster-report-missing')
        costs = [timings[f] for f in members if f in timings]
        result.update({'nativeInputCount': len(observed_input), 'nativeStateCount': len(state_window),
                       'naturalFrameIds': members, 'naturalFrameCount': len(members),
                       'observedRasterFrameCountPerActiveSecond': len(costs) * 1e6 / duration if duration > 0 else None,
                       'shortBurstUnder100ms': duration < 100000,
                       'qualified': not issues})
        vsync_gaps = [b['vsyncStartMicros'] - a['vsyncStartMicros'] for a, b in zip(costs, costs[1:])]
        finish_gaps = [b['rasterFinishMicros'] - a['rasterFinishMicros'] for a, b in zip(costs, costs[1:])]
        result['vsyncIntervalMicros'] = stats(vsync_gaps)
        result['rasterFinishIntervalMicros'] = stats(finish_gaps)
        result['rasterIntervalProductionRate'] = ((len(costs) - 1) * 1e6 /
            (costs[-1]['rasterFinishMicros'] - costs[0]['rasterFinishMicros'])) \
            if len(costs) > 1 and costs[-1]['rasterFinishMicros'] > costs[0]['rasterFinishMicros'] else None
        for name in ('buildMicros', 'rasterMicros', 'totalSpanMicros'):
            result[name] = stats([t[name] for t in costs])
        result['vsyncGapsOver16667us'] = sum(v > 16667 for v in vsync_gaps)
        result['vsyncGapsOver33334us'] = sum(v > 33334 for v in vsync_gaps)
        if not issues:
            # Overlapping scroll intervals cannot be counted twice.
            if accepted_frame_ids.intersection(members):
                issues.append('overlapping-motion-intervals')
                result['qualified'] = False
            else:
                accepted_frame_ids.update(members)
                accepted_duration += duration
    fail(bool(trials), 'no-reader-motion-trials')
    qualified = [trial for trial in trials if trial.get('qualified')]
    fail(bool(qualified), 'no-qualified-real-motion-intervals')
    cpu_rows = [counter_sample(e) for e in events if e.get('event') == 'boundary-cpu']
    cpu_by_kind = {}
    for kind in sorted({r['raw'].get('kind') for r in cpu_rows}):
        rows = [r for r in cpu_rows if r['raw'].get('kind') == kind]
        valid = [r for r in rows if r['qualified']]
        cpu_by_kind[kind] = {'allCount': len(rows), 'qualifiedCount': len(valid),
            'outcomes': dict(Counter(r['raw'].get('outcome') for r in rows)),
            'wallMicrosIncludingCounterSnapshots': stats([r['wallMicros'] for r in valid]),
            'threadCycles': stats([r['cyclesDelta'] for r in valid]),
            'threadCpu100ns': stats([r['threadCpu100nsDelta'] for r in valid]),
            'zeroThreadCpuDeltaCount': sum(r['threadCpu100nsDelta'] == 0 for r in valid), 'rawSamples': rows}
    return {'qualifiedPassiveRasterPopulation': not errors, 'errors': errors,
        'displayedFpsMeasured': False, 'foregroundQualification': '20ms plus event/callback-observed states; not physical visibility',
        'observerClosed': any(e.get('event') == 'observer-closed' for e in events),
        'missingRasterFrameIds': missing, 'unmatchedRasterFrameIdsOutsideObservedPopulation': unmatched,
        'allMotionTrials': trials, 'qualifiedMotionTrialCount': len(qualified),
        'totalQualifiedActiveSeconds': accepted_duration / 1e6,
        'uniqueQualifiedRasterFrameCount': len(accepted_frame_ids),
        'pooledRasterFrameObservationsPerActiveSecond': len(accepted_frame_ids) * 1e6 / accepted_duration if accepted_duration else None,
        'boundaryCounterPopulations': cpu_by_kind,
        'limitations': [
            'Rates describe natural Flutter rasterized-frame production, not app display or photons.',
            'Very short scroll bursts are retained; boundary frames straddle interval endpoints, so count/duration can be unstable.',
            'No-frame stalls remain in the full active-duration denominator.',
            '16667/33334us are disclosed reference budgets, not measured monitor refresh or new acceptance thresholds.',
            'Thread CPU zero deltas mean below/coarse counter resolution, not zero execution cost.',
            'Counter snapshots/logging overhead is retained; calibration is not subtracted.',
            'Raw thread cycles must not be converted to elapsed time.',
            'This audit alone does not prove physical display cadence, integratedGPU or Android performance.']}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--run', required=True)
    parser.add_argument('--operator-review', required=True, help='Owned relative actual Sky review JSON')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    root = base.owned_root(args.root)
    base.marker(root)
    base.require(base.RUN_ID.fullmatch(args.run) is not None, 'Known run ID required')
    launch_file = base.owned_file(root, f'ordinary-perf-launch-{args.run}.json')
    launch = base.json_read(launch_file)
    base.require(launch.get('mode') in ('cadence', 'boundary') and launch.get('phase') == 'measurement'
        and launch.get('status') == 'exited', 'Exited passive measurement process required')
    bundle = base.verify_release_bundle(Path(launch['exe']), Path(launch['releaseBundle']['manifest']))
    base.require(bundle == launch['releaseBundle'] and launch.get('bundleVerifiedAfterExit') is True,
                 'Exact ordinary bundle changed or missing post-exit verification')
    seal_file = base.owned_file(root, 'ordinary-perf-seal.json')
    seal = base.json_read(seal_file)
    base.require(launch.get('setupSealSha256') == base.digest(seal_file) and
        launch.get('workloadMarkerSha256') == base.digest(root / 'ordinary-perf-input.json') and
        bundle['manifestSha256'] == seal['releaseBundleManifestSha256'] and
        bundle['filesSha256'] == seal['releaseBundleFilesSha256'], 'Setup/source/bundle seal mismatch')
    review_file = base.owned_file(root, args.operator_review)
    review = base.json_read(review_file)
    base.require(review.get('format') == 'ordinary-cadence-sky-review-v058' and
        review.get('operator') == 'Sky' and review.get('runId') == args.run and
        review.get('syntheticOnly') is True and review.get('originalReaderVerified') is True,
        'Actual Sky original-reader review required')
    screenshots = []
    for frame in review.get('screenshots', []):
        path = base.owned_file(root, frame['path'])
        base.require(path.read_bytes()[:8] == b'\x89PNG\r\n\x1a\n' and base.digest(path) == frame['sha256'],
                     'Operator screenshot missing/changed/not PNG')
        screenshots.append(frame)
    base.require(len(screenshots) >= 2, 'Retained before/after original reader screenshots required')
    log = base.owned_file(root, f'ordinary-perf-{args.run}.jsonl')
    result = audit(base.json_lines(log), set(review.get('verifiedRealMotionScrollIds', [])))
    result.update({'format': 'ordinary-cadence-counter-audit-v058', 'createdUtc': base.utc(),
        'launchFile': str(launch_file), 'launchSha256': base.digest(launch_file),
        'log': str(log), 'logSha256': base.digest(log), 'releaseBundle': bundle,
        'operatorReview': review, 'operatorReviewSha256': base.digest(review_file),
        'accountOrLiveApiRequestsByTool': 0, 'realInputByThisTool': False})
    base.require(not args.output.exists() and base.canonical(args.output.parent) == root,
                 'New output within owned workload required')
    base.json_write(args.output, result)
    print(json.dumps({key: result[key] for key in ('qualifiedPassiveRasterPopulation', 'errors',
        'qualifiedMotionTrialCount', 'totalQualifiedActiveSeconds', 'uniqueQualifiedRasterFrameCount')}, ensure_ascii=False))


if __name__ == '__main__':
    main()
