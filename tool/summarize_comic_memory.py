"""Join same-host UTC samples with native application phases; never force GC."""
import argparse
import csv
import json
import statistics
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--root', required=True)
parser.add_argument('--kind', choices=['comic', 'pdf'], default='comic')
args = parser.parse_args()
root = Path(args.root).resolve()
marker = json.loads((root / f'{args.kind}-probe-input.json').read_text(encoding='utf-8-sig'))
report = json.loads((root / 'report.json').read_text(encoding='utf-8-sig'))
process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
assert marker['synthetic'] and report['verified'] and report['cycles'] == 30 and report['requests'] == 0
assert report['libraryClosedBeforeReport'] and report['screenshotsCaptured'] is False
with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
    samples = [{k: int(v) for k, v in row.items()} for row in csv.DictReader(stream)]
assert samples and all(s['observedChildren'] == 0 for s in samples)
closed = []
phases = []
for phase in report['phases']:
    sample = min(samples, key=lambda s: abs(s['utcMs'] - phase['utcMs']))
    distance = abs(sample['utcMs'] - phase['utcMs'])
    assert distance <= 1500, (phase['name'], distance)
    item = {**phase, 'nearestSampleMs': distance, 'privateCommitMiB': sample['privateCommitBytes'] / 1048576}
    phases.append(item)
    if phase['name'].startswith('closed-'): closed.append(item)
assert len(closed) == 30 and [p['cycle'] for p in closed] == list(range(30))
first = closed[5:15]; last = closed[20:30]
result = {'verified': True, 'cycles': 30, 'books': marker['books'],
          'osPeakWorkingSetMiB': process['osPeakWorkingSetMiB'],
          'osPeakPrivateCommitMiB': process['osPeakPrivateCommitMiB'],
          'closedRssMedianAfterWarmupMiB': statistics.median(p['rssMiB'] for p in first),
          'closedRssMedianLast10MiB': statistics.median(p['rssMiB'] for p in last),
          'closedPrivateMedianAfterWarmupMiB': statistics.median(p['privateCommitMiB'] for p in first),
          'closedPrivateMedianLast10MiB': statistics.median(p['privateCommitMiB'] for p in last),
          'closedLast10RssRangeMiB': [min(p['rssMiB'] for p in last), max(p['rssMiB'] for p in last)],
          'closedLast10PrivateRangeMiB': [min(p['privateCommitMiB'] for p in last), max(p['privateCommitMiB'] for p in last)],
          'maxDecodedCacheBytes': max(p.get('cachedPageImageBytes', p['cachedImageBytes']) for p in phases),
          'maxMeasuredNativePages': max(p.get('measuredNativePages', 0) for p in phases),
          'observedChildren': process['observedChildren'], 'childCheckIntervalMs': process['childCheckIntervalMs'],
          ('ordinaryPdfBudgetMiB' if args.kind == 'pdf' else 'ordinaryComicBudgetMiB'): 450, 'stressImportBudgetMiB': 600,
          'maxTextCachePages': max(p.get('cachedTextPages', 0) for p in phases),
          'maxTextCacheEstimatedBytes': max(p.get('cachedTextEstimatedBytes', 0) for p in phases),
          'androidPssValidated': False, 'integratedGpuValidated': False,
          'closedSamples': closed, 'phases': phases,
          'limits': report['limits'],
          'counterReference': 'https://learn.microsoft.com/en-us/windows/win32/api/psapi/ns-psapi-process_memory_counters_ex'}
(root / 'memory-summary.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({k: v for k, v in result.items() if k not in ('phases', 'closedSamples', 'books')}, ensure_ascii=False))
