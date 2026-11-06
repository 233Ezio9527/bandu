"""Compare two owned synthetic Release runs by UTC-aligned process samples."""
import argparse
import csv
import hashlib
import json
import statistics
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('before', type=Path)
parser.add_argument('after', type=Path)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--expected-cycles',type=int,choices=[4,30],default=30)
parser.add_argument('--allow-added-epub-notes',action='store_true',help='Explicitly compare the same base input with an added auxiliary-note workload; never an identical-workload optimization claim')
parser.add_argument('--allow-added-report-access',action='store_true',help='Explicitly compare with an added report spoiler acknowledgement workload')
parser.add_argument('--allow-added-fallback',action='store_true',help='Explicitly compare with an added synthetic fallback topic workload')
parser.add_argument('--allow-added-markdown',action='store_true',help='Explicitly compare with an added large Markdown and local-image workload')
parser.add_argument('--allow-added-local-font',action='store_true')
parser.add_argument('--allow-added-original-identity',action='store_true')
parser.add_argument('--allow-candidate-original-identity',action='store_true')
parser.add_argument('--allow-added-summary-edits',action='store_true')
args = parser.parse_args()


def read_run(root):
    root = root.resolve()
    assert root.name.startswith('bandu-full-')
    report = json.loads((root / 'report.json').read_text(encoding='utf-8-sig'))
    process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
    marker = json.loads((root / 'memory-probe-input.json').read_text(encoding='utf-8-sig'))
    preparation = json.loads((root / 'analysis-preparation.json').read_text(encoding='utf-8'))
    assert marker['synthetic'] and marker['cycles'] == args.expected_cycles and marker['reportUi']
    assert report['verified'] and report['attemptedRequests'] == process['observedChildren'] == 0
    samples = list(csv.DictReader((root / 'process-memory.csv').open(encoding='utf-8-sig')))
    phases = {}
    errors = []
    for phase in report['phases']:
        sample = min(samples, key=lambda row: abs(int(row['utcMs']) - phase['utcMs']))
        error = abs(int(sample['utcMs']) - phase['utcMs'])
        assert error <= 1500, (phase['name'], error)
        errors.append(error)
        phases[phase['name']] = {
            'privateMiB': int(sample['privateCommitBytes']) / 1048576,
            'workingSetMiB': int(sample['workingSetBytes']) / 1048576,
            'mountedElements': phase['mountedElements'],
            'sampleDeltaMs': error,
        }
    closed = [p['privateMiB'] for name, p in phases.items() if name.startswith('shelf-return-')]
    assert len(closed) == args.expected_cycles
    with (root / 'originals/probe.txt').open('rb') as stream:
        original_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
    return {
        'root': str(root), 'originalSha256': original_hash,
        'input': {key: value for key, value in marker.items() if key != 'fixture'},
        'canonicalSha256Utf8': preparation['canonicalSha256Utf8'],
        'preparedSegments': preparation['segments'],
        'osPeakWorkingSetMiB': process['osPeakWorkingSetMiB'],
        'osPeakPrivateCommitMiB': process['osPeakPrivateCommitMiB'],
        'private250MiBTargetMet': process['osPeakPrivateCommitMiB'] <= 250,
        'closedWarmMedianMiB': statistics.median(closed[2:10]),
        'closedLastTenMedianMiB': statistics.median(closed[-10:]),
        'closedSampleCount':len(closed),
        'maxPhaseSampleDeltaMs': max(errors), 'phases': phases,
    }


before, after = read_run(args.before), read_run(args.after)
for field in ('originalSha256', 'canonicalSha256Utf8', 'preparedSegments'):
    assert before[field] == after[field], field
input_before,input_after=dict(before['input']),dict(after['input'])
if args.allow_added_epub_notes:
    assert not input_before.pop('epubNotes',False) and input_after.pop('epubNotes',False) is True
if args.allow_added_report_access:
    assert not input_before.pop('reportAccess',False) and input_after.pop('reportAccess',False) is True
if args.allow_added_fallback:
    assert not input_before.pop('fallbackUi',False) and input_after.pop('fallbackUi',False) is True
if args.allow_added_markdown:
    assert not input_before.pop('markdownUi',False) and input_after.pop('markdownUi',False) is True
if args.allow_added_local_font:
    assert not input_before.pop('localFontUi',False) and input_after.pop('localFontUi',False) is True
if args.allow_added_original_identity:
    assert not input_before.pop('originalIdentity',False) and input_after.pop('originalIdentity',False) is True
if args.allow_candidate_original_identity:
    assert not input_before.pop('originalIdentityCandidates',False) and input_after.pop('originalIdentityCandidates',False) is True
if args.allow_added_summary_edits:
    assert not input_before.pop('summaryEditsUi',False) and input_after.pop('summaryEditsUi',False) is True
assert input_before==input_after, 'base input'
names_before, names_after = set(before['phases']), set(after['phases'])
assert names_before <= names_after, sorted(names_before - names_after)
result = {
    'verifiedComparableInputs': True,
    'identicalInput':not (args.allow_added_epub_notes or args.allow_added_report_access or args.allow_added_fallback or args.allow_added_markdown or args.allow_added_local_font or args.allow_added_original_identity or args.allow_candidate_original_identity or args.allow_added_summary_edits),
    'additionalWorkload':{**({'epubNotes':True} if args.allow_added_epub_notes else {}), **({'reportAccess':True} if args.allow_added_report_access else {}), **({'fallbackUi':True} if args.allow_added_fallback else {}), **({'markdownUi':True} if args.allow_added_markdown else {}), **({'localFontUi':True} if args.allow_added_local_font else {}), **({'originalIdentity':True} if args.allow_added_original_identity else {}), **({'candidateOriginalIdentity':True} if args.allow_candidate_original_identity else {}), **({'summaryEditsUi':True} if args.allow_added_summary_edits else {})},
    'samePhaseSequence': list(before['phases']) == list(after['phases']),
    'additionalAfterPhases': sorted(names_after - names_before),
    'before': before, 'after': after,
    'peakPrivateReductionMiB': before['osPeakPrivateCommitMiB'] - after['osPeakPrivateCommitMiB'],
    'limits': 'Single-host observations; extra tail-scroll phases change the workload when present. Not a cross-device or long-duration guarantee.',
}
assert not args.output.exists(), 'Never overwrite a comparison artifact'
args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({k: v for k, v in result.items() if k not in ('before', 'after')}))
print(json.dumps({name: {k: run[k] for k in ('osPeakPrivateCommitMiB', 'closedLastTenMedianMiB', 'private250MiBTargetMet')} for name, run in [('before', before), ('after', after)]}))
