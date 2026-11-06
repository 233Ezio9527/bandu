"""Summarize only the four controlled, valid Release probes (not old env trials)."""
import csv
import json
from pathlib import Path

project = Path(__file__).resolve().parent.parent
cases = [
    ('impeller-with-screenshots', 'native-default', True, 'platform default'),
    ('skia-with-screenshots', 'native-skia', True, '--renderer=skia'),
    ('impeller-no-screenshots', 'noshots-default', False, 'platform default'),
    ('skia-no-screenshots', 'noshots-skia', False, '--renderer=skia'),
]
results = []
for label, folder, screenshots, argument in cases:
    root = Path('D:/codex-toolchains/benchmarks') / ('bandu-full-v017-' + folder)
    assert not (root / 'invalid-comparison.json').exists()
    assert not (root / 'error.txt').exists()
    report = json.loads((root / 'report.json').read_text(encoding='utf-8-sig'))
    process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
    assert report['verified'] and report['attemptedRequests'] == 0
    assert report['historyMarkdownVerified'] and report['libraryClosedBeforeReport']
    assert report['screenshotsCaptured'] is screenshots
    assert report['rendererArgument'] == argument
    assert report['input']['books'] == 1000 and report['input']['largeBookUnits'] == 20_000_000
    phases = report['phases']
    assert len(phases) == 34
    assert phases[-1]['name'] == 'shelf-idle' and phases[-1]['readerSurfaces'] == 0
    assert sum(p['name'].startswith('history-expanded-') for p in phases) == 4
    samples = list(csv.DictReader((root / 'process-memory.csv').open(encoding='utf-8-sig')))
    assert len(samples) == process['samples'] and len(samples) > 300
    phase_summary = []
    for phase in phases:
        row = min(samples, key=lambda item: abs(int(item['ms']) - phase['ms']))
        phase_summary.append({**phase, 'sampledPrivateCommitMiB': int(row['privateCommitBytes']) / 1048576})
    stderr = (root / 'stderr.log').read_text(encoding='utf-8', errors='replace')
    results.append({
        'case': label, 'report': str(root / 'report.json'),
        'mode': report['mode'], 'screenshots': screenshots,
        'osPeakRssMiB': report['peakRssMiB'],
        'sampledPeakWorkingSetMiB': process['peakWorkingSetMiB'],
        'sampledPeakPrivateCommitMiB': process['peakPrivateCommitMiB'],
        'finalRssMiB': phases[-1]['rssMiB'],
        'finalSampledPrivateCommitMiB': phase_summary[-1]['sampledPrivateCommitMiB'],
        'nativeAccessibilityWarnings': stderr.count('Failed to update ui::AXTree'),
        'phases': phase_summary,
    })
result = {'verified': True, 'cases': results,
          'binary': json.loads((project / 'artifacts/memory-binaries-v017.json').read_text(encoding='utf-8-sig')),
          'host': json.loads((project / 'artifacts/memory-host-v017.json').read_text(encoding='utf-8-sig')),
          'limits': 'Four automated cycles per case, synthetic text and metadata, hidden forced warm-up frames. Not foreground FPS, integrated-GPU certification, image/PDF stress, long-duration use, or Android PSS.'}
(project / 'artifacts/full-memory-v017-final.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps([{k: v for k, v in case.items() if k not in ('phases', 'mode')} for case in results], ensure_ascii=True))
