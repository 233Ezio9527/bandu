"""Audit a 30-cycle complete-app synthetic text run, including raw source marks."""
import argparse
import csv
import hashlib
import json
import sqlite3
import statistics
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--expected-highlights', type=int, default=5000, choices=[0, 5000])
parser.add_argument('--expected-schema', type=int, default=15, choices=[15,16,17])
args = parser.parse_args()
root = args.root.resolve()
marker = json.loads((root / 'memory-probe-input.json').read_text(encoding='utf-8-sig'))
report = json.loads((root / 'report.json').read_text(encoding='utf-8-sig'))
process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
assert marker['synthetic'] and marker['cycles'] == 30 and marker['compactCycles']
assert marker['highlights'] == args.expected_highlights and marker['largeBookUnits'] == 20000000
assert report['verified'] and report['attemptedRequests'] == 0
assert report['libraryClosedBeforeReport'] and report['historyMarkdownVerified']
assert not report['screenshotsCaptured']
assert process['observedChildren'] == 0
phases = report['phases']
usage_records = marker.get('usageRecords',0)
assert usage_records in (0,10000)
quota_ui = marker.get('quotaUi',False)
assert not quota_ui or usage_records == 10000
assert len(phases) == (161 if usage_records else 158) + (6 if quota_ui else 0) + (6 if marker.get('analysisUi') else 0)
assert len([p for p in phases if p['name'].startswith('quota-')]) == (3 if quota_ui else 0)
assert len([p for p in phases if p['name'].startswith('filters-')]) == (3 if quota_ui else 0)
if marker.get('analysisUi'):
    assert len([p for p in phases if p['name'].startswith('analysis-after-')]) == 3
    expected_utf8 = hashlib.sha256((root / 'originals/probe.txt').read_bytes()).hexdigest()
    for cycle in (0,14,29):
        estimate = json.loads((root / f'analysis-estimate-{cycle}.json').read_text(encoding='utf-8'))
        assert estimate['rawUnits'] == 20000000 and estimate['packets'] == 13333
        assert estimate['canonicalSha256Utf8'] == expected_utf8 and estimate['exactTokenizer'] is False
usage_phases = [p for p in phases if p['name'].startswith('usage-')]
assert len(usage_phases) == (3 if usage_records else 0)
assert all(0 < p['mountedUsageRows'] <= 30 for p in usage_phases)
readers = [p for p in phases if p['name'].startswith('reader-open-')]
closed = [p for p in phases if p['name'].startswith('shelf-return-')]
jumps = [p for p in phases if p['name'].startswith('reader-') and not p['name'].startswith('reader-open-')]
assert len(readers) == len(closed) == 30 and len(jumps) == 90
assert len([p for p in phases if p['name'].startswith('history-expanded-')]) == 3
if args.expected_highlights:
    assert all(p['savedHighlightRanges'] > 0 for p in jumps if p['name'].endswith('-0'))
    if 'paintedHighlightRectangles' in phases[0]:
        assert all(p['paintedHighlightRectangles'] > 0 for p in jumps if p['name'].endswith('-0'))
else:
    assert all(p['savedHighlightRanges'] == 0 for p in phases)
assert phases[-1]['name'] == 'shelf-idle' and phases[-1]['readerSurfaces'] == 0
assert max(p['readerSurfaces'] for p in phases) <= 5
with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
    samples = [{key: int(value) for key, value in row.items()} for row in csv.DictReader(stream)]
assert len(samples) == process['samples'] and all(s['observedChildren'] == 0 for s in samples)
for phase in phases:
    sample = min(samples, key=lambda s: abs(s['utcMs'] - phase['utcMs']))
    assert abs(sample['utcMs'] - phase['utcMs']) <= 1500
    phase['sampledPrivateCommitMiB'] = sample['privateCommitBytes'] / 1048576

db = sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)
db.row_factory = sqlite3.Row
try:
    assert db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    assert db.execute('PRAGMA user_version').fetchone()[0] == args.expected_schema
    if usage_records:
        assert tuple(db.execute('SELECT count(*),sum(reported_total),count(reported_total) FROM ai_usage_attempts').fetchone()) == (10000,3600000,9000)
        assert db.execute("SELECT count(*) FROM ai_usage_attempts WHERE state<>'complete'").fetchone()[0] == 0
    assert db.execute('SELECT count(*) FROM books').fetchone()[0] == 1000
    assert db.execute('SELECT count(*) FROM ai_explanations').fetchone()[0] == 1000
    assert db.execute('SELECT count(*) FROM quotes WHERE book_id=1').fetchone()[0] == args.expected_highlights
    assert db.execute('SELECT count(*) FROM reading_marks WHERE book_id=1').fetchone()[0] == args.expected_highlights
    assert db.execute('SELECT count(*) FROM api_profiles').fetchone()[0] == 0
    canonical = hashlib.sha256()
    units = 0
    for ordinal, row in enumerate(db.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=1 ORDER BY ordinal')):
        assert row['ordinal'] == ordinal and row['start'] == units
        data = row['body'].encode('utf-16-le')
        canonical.update(data)
        units += len(data) // 2
    assert units == 20000000
    source = hashlib.sha256()
    with (root / 'originals/probe.txt').open(encoding='utf-8', newline='') as stream:
        while text := stream.read(65536):
            source.update(text.encode('utf-16-le'))
    assert source.digest() == canonical.digest()
    for row in db.execute('SELECT start,end,body FROM quotes WHERE book_id=1'):
        base, body = db.execute('SELECT start,body FROM blocks WHERE book_id=1 AND start<=? ORDER BY start DESC LIMIT 1', (row['start'],)).fetchone()
        raw = body.encode('utf-16-le')
        assert raw[(row['start']-base)*2:(row['end']-base)*2].decode('utf-16-le') == row['body']
finally:
    db.close()

first, last = closed[5:15], closed[20:30]
result = {'verified': True, 'cycles': 30, 'distantJumps': 90, 'books': 1000,
          'historyRecords': 1000, 'savedHighlights': args.expected_highlights, 'largeBookUnits': units,
          'canonicalSha256': canonical.hexdigest(),
          'osPeakWorkingSetMiB': process['osPeakWorkingSetMiB'],
          'osPeakPrivateCommitMiB': process['osPeakPrivateCommitMiB'],
          'closedPrivateMedianAfterWarmupMiB': statistics.median(p['sampledPrivateCommitMiB'] for p in first),
          'closedPrivateMedianLast10MiB': statistics.median(p['sampledPrivateCommitMiB'] for p in last),
          'closedLast10PrivateRangeMiB': [min(p['sampledPrivateCommitMiB'] for p in last), max(p['sampledPrivateCommitMiB'] for p in last)],
          'maxMountedReaderSurfaces': max(p['readerSurfaces'] for p in phases),
          'maxLoadedHighlightRanges': max(p['savedHighlightRanges'] for p in phases),
          'syntheticUsageRecords': usage_records,
          'quotaAndFilterUiVerified':quota_ui,
          'fullBookEstimateScansVerified':3 if marker.get('analysisUi') else 0,
          'maxMountedUsageRows':max(p.get('mountedUsageRows',0) for p in phases),
          'maxPaintedHighlightRectangles': max(p.get('paintedHighlightRectangles', 0) for p in phases),
          'ordinaryNovelBudgetMiB': 250, 'observedChildren': 0, 'realRequests': 0,
          'noForcedGc': True, 'androidPssValidated': False, 'integratedGpuValidated': False,
          'limits': report['limits'], 'phases': phases}
(root / 'memory-summary.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({key: value for key, value in result.items() if key != 'phases'}, ensure_ascii=False))
