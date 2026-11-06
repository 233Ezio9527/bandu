"""Audit the owned full-app Release probe; report budget misses without hiding them."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import sqlite3
import statistics
import zipfile
import xml.etree.ElementTree as ET

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--prior-original-fingerprint', type=Path,
                    help='Explicit prior synthetic-fixture fingerprint when no per-run prelaunch hash was captured')
parser.add_argument('--require-long-answer-tail', action='store_true')
parser.add_argument('--require-as-read-admission', action='store_true')
parser.add_argument('--require-chapter-editor', action='store_true')
parser.add_argument('--require-reading-palette', action='store_true')
parser.add_argument('--require-idea-management', action='store_true')
parser.add_argument('--require-api-configuration', action='store_true')
parser.add_argument('--require-usage-cost', action='store_true')
parser.add_argument('--require-auxiliary-note', action='store_true')
parser.add_argument('--require-report-access', action='store_true')
parser.add_argument('--require-fallback', action='store_true')
parser.add_argument('--require-markdown', action='store_true')
parser.add_argument('--require-local-font', action='store_true')
parser.add_argument('--require-original-identity', action='store_true')
parser.add_argument('--require-summary-edits', action='store_true')
parser.add_argument('--expected-cycles', type=int, choices=[4,30], default=30)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith(('bandu-full-v026-', 'bandu-full-v027-', 'bandu-full-v028-', 'bandu-full-v029-', 'bandu-full-v030-', 'bandu-full-v031-', 'bandu-full-v032-', 'bandu-full-v033-', 'bandu-full-v034-', 'bandu-full-v035-', 'bandu-full-v036-', 'bandu-full-v037-', 'bandu-full-v038-', 'bandu-full-v039-', 'bandu-full-v040-', 'bandu-full-v041-', 'bandu-full-v043-', 'bandu-full-v044-'))
report = json.loads((root / 'report.json').read_text(encoding='utf-8-sig'))
process = json.loads((root / 'process-summary.json').read_text(encoding='utf-8-sig'))
assert report['verified'] and report['attemptedRequests'] == 0 and report['libraryClosedBeforeReport']
assert report['input']['reportUi'] and report['input']['analysisUi']
assert report['input']['cycles'] == args.expected_cycles and report['screenshotsCaptured'] is False
cycles=args.expected_cycles
jumps_per_cycle=3 if report['input']['compactCycles'] else 4
assert process['observedChildren'] == 0 and not (root / 'error.txt').exists()
preparation = json.loads((root / 'analysis-preparation.json').read_text(encoding='utf-8'))
material = json.loads((root / 'report-memory.json').read_text(encoding='utf-8'))
admission = None
chapter_editor = None
palette = None
ideas = None
configuration = None
costs = None
notes = None
access = None
fallback = None
markdown = None
local_font = None
original_identity = None
if args.require_original_identity:
    from verify_original_identity_memory import audit_original_identity
    original_identity=audit_original_identity(root,report)
if args.require_local_font:
    from verify_local_font_memory import audit_local_font
    local_font=audit_local_font(root,report)
if args.require_markdown:
    from verify_markdown_memory import audit_markdown
    markdown=audit_markdown(root,report)
if args.require_fallback:
    fallback=json.loads((root/'fallback-probe.json').read_text(encoding='utf-8'))
    assert report['input']['fallbackUi'] is True
    assert fallback['synthetic'] and fallback['realApiRequests']==fallback['networkRequests']==0
    assert fallback['cycles']==fallback['retainedVersions']==4 and fallback['attempts']==8
    assert fallback['actualProfile']=='backup' and fallback['taskOutputCap']==2048
    assert len(fallback['outputUnits'])==4 and all(3200<n<8192 for n in fallback['outputUnits'])
    assert all(fallback[k] for k in ('mainLedgerPreserved','mainSettingsPreserved','mainReadRangesPreserved'))
    assert fallback['mountedPagesAfterClose']==0 and fallback['forcedGc'] is False
    with sqlite3.connect((root/'fallback-scratch.sqlite').as_uri()+'?mode=ro',uri=True) as scratch:
        assert scratch.execute('PRAGMA user_version').fetchone()==((26 if root.name.startswith('bandu-full-v044-') else 25 if root.name.startswith(('bandu-full-v041-','bandu-full-v043-')) else 24 if root.name.startswith('bandu-full-v040-') else 23 if root.name.startswith('bandu-full-v039-') else 22 if root.name.startswith('bandu-full-v038-') else 21),)
        assert scratch.execute('PRAGMA integrity_check').fetchone()==('ok',)
        assert not scratch.execute('PRAGMA foreign_key_check').fetchall()
        assert scratch.execute('SELECT COUNT(*) FROM books').fetchone()==(1,)
        assert scratch.execute('SELECT COUNT(*) FROM read_ranges').fetchone()==(0,)
        text=''.join(r[0] for r in scratch.execute('SELECT body FROM blocks ORDER BY ordinal'))
        versions=scratch.execute('SELECT start,end,source,profile,content,status,usage,attempts FROM ai_explanations ORDER BY id').fetchall()
        assert len(versions)==4
        for index,row in enumerate(versions):
            assert row[:3]==(0,len(text.encode('utf-16-le'))//2,text)
            profile=json.loads(row[3]);assert profile['id']==profile['model']=='backup' and profile['maxTokens']==2048
            assert len(row[4])==fallback['outputUnits'][index] and row[5:]==('complete',None,2)
        rows=scratch.execute('SELECT profile_id,model,attempt,state,output_limit,reported_total FROM ai_usage_attempts ORDER BY id').fetchall()
        assert len(rows)==8
        for index,row in enumerate(rows):
            identity='primary' if index%2==0 else 'backup'
            assert row==(identity,identity,index%2+1,'retried' if index%2==0 else 'complete',2048,None)
if args.require_report_access:
    access=json.loads((root/'report-access-probe.json').read_text(encoding='utf-8'))
    assert report['input']['reportAccess'] is True
    assert access['synthetic'] and access['realApiRequests']==0
    assert access['cycles']==access['confirmations']==4
    assert access['reportId']==material['reportId']
    assert all(access[key] for key in ('readRangesPreserved','settingsPreserved','ledgerPreserved','reopenedBlocked','scopeChangeRevoked'))
    assert access['mountedPagesAfterClose']==0 and access['forcedGc'] is False
if args.require_auxiliary_note:
    notes=json.loads((root/'epub-note-probe.json').read_text(encoding='utf-8'))
    note_input=json.loads((root/'epub-note-input.json').read_text(encoding='utf-8'))
    assert report['input']['epubNotes'] is True
    assert notes['synthetic'] and notes['realApiRequests']==0 and notes['cycles']==4
    assert notes['sourceUnits']==note_input['sourceUnits']==540000
    assert notes['resourceBytes']==note_input['resourceBytes']<2*1024*1024
    assert notes['sourcePreserved'] and notes['filteredLocally'] and notes['ledgerAttemptsPreserved']
    assert notes['mountedPagesAfterClose']==notes['canonicalRowsAdded']==0
    assert notes['maxPreviewUnits']==32768 and notes['automaticGarbageCollectionRequested'] is False
    with (root/'auxiliary-fixture.epub').open('rb') as stream:
        assert hashlib.file_digest(stream,'sha256').hexdigest()==notes['sourceSha256']==note_input['sha256']
    with zipfile.ZipFile(root/'auxiliary-fixture.epub') as archive:
        raw=archive.read('OEBPS/notes.xhtml')
        assert len(raw)==notes['resourceBytes']
        element=next(e for e in ET.fromstring(raw).iter() if e.attrib.get('id')=='note')
        text=''.join(element.itertext())
        assert len(text)==540000
        expected=len(text[:32768].replace('广告',''))
        assert notes['previewUnits']==[expected]*4 and 10000<expected<=32768
if args.require_usage_cost:
    costs=json.loads((root/'usage-cost-probe.json').read_text(encoding='utf-8'))
    assert costs['synthetic'] and costs['realApiRequests']==0
    assert costs['seededAttempts']==10000 and costs['pricedAttempts']==9000
    assert costs['missingSplitAttempts']==1000 and costs['expectedCost']=='8.100000 CNY'
    assert costs['cycles']==4 and costs['mountedPagesAfterClose']==0
    assert costs['originalLedgerTotalsPreserved'] and costs['temporaryPricingFieldsRestored']
    assert costs['costQueryBatchLimit']==128 and costs['uiPageLimit']==30
if args.require_api_configuration:
    configuration=json.loads((root/'api-configuration-probe.json').read_text(encoding='utf-8'))
    assert configuration['synthetic'] and configuration['realApiRequests']==0
    assert configuration['cycles']==configuration['closedCycles']==4
    assert configuration['mountedPagesAfterClose']==0
    assert configuration['taskPromptCount']==8 and configuration['unitsPerPrompt']==4000
    assert configuration['commonPromptUnits']==4000 and configuration['modelsPerCycle']==1000
    assert configuration['automaticGarbageCollectionRequested'] is False
if args.require_idea_management:
    ideas=json.loads((root/'ideas-probe.json').read_text(encoding='utf-8'))
    assert report['input']['ideaUi'] and ideas['synthetic'] and ideas['realApiRequests']==0
    assert ideas['seededIdeas']==ideas['seededRevisions']==10000 and ideas['editedVersions']==20
    assert ideas['finalRevisions']==10020 and 7000<=ideas['bodyUnits']<=8000
    assert ideas['boundedListPage']==ideas['boundedRevisionPage']==20
if args.require_reading_palette:
    palette = json.loads((root / 'palette-probe.json').read_text(encoding='utf-8'))
    assert palette['synthetic'] and palette['realApiRequests'] == 0 and palette['perBook'] == 1
    assert palette['analysisRevisionBefore'] == palette['analysisRevisionAfter']
    assert palette['night']['foreground'] == 0xffdfe4e0 and palette['night']['background'] == 0xff181c20
    assert palette['night']['firstLineIndent'] == 2
    assert palette['restored']['foreground'] == palette['restored']['background'] == 0
    assert palette['restored']['firstLineIndent'] == -1
    assert abs(palette['sourcePositionAfter'] - palette['sourcePositionBefore']) <= palette['maxAnchorDriftUnits'] == 120
if args.require_chapter_editor:
    chapter_editor = json.loads((root / 'chapter-editor-probe.json').read_text(encoding='utf-8'))
    assert chapter_editor['synthetic'] and chapter_editor['realApiRequests'] == 0
    assert chapter_editor['edited'] is False and chapter_editor['titleCeiling'] == 3000
    assert chapter_editor['analysisRevisionBefore'] == chapter_editor['analysisRevisionAfter']
    assert chapter_editor['queriedChapters'] == 100
if args.require_as_read_admission:
    admission = json.loads((root / 'as-read-admission.json').read_text(encoding='utf-8'))
    assert admission['synthetic'] and admission['realApiRequests'] == 0
    assert admission['runPermissionGranted'] is False and admission['maxBatch'] == 64
    assert admission['explicitSyntheticReadRange'] == [0, 3000]
    assert admission['canonicalSha256Utf8'] == preparation['canonicalSha256Utf8']
    assert admission['preparedSegments'] == preparation['segments']
    assert len(admission['admittedSegmentIds']) == 2
assert preparation['preparedWithoutModel'] and preparation['realRequests'] == 0
assert material['synthetic'] and material['generatedModelOutputs'] == material['realRequests'] == 0
assert material['seededMaterialOutputs'] == material['seededReportVersions'] == 1
fingerprint = root / 'original-before.json'
captured_before_run = fingerprint.exists()
if not captured_before_run:
    assert args.prior_original_fingerprint is not None, 'No captured pre-run original fingerprint'
    fingerprint = args.prior_original_fingerprint.resolve()
    assert fingerprint.parent.name.startswith('bandu-full-') and fingerprint.parent != root
original_before = json.loads(fingerprint.read_text(encoding='utf-8'))
assert original_before['measuredBeforeDiagnosticAppStarted']
assert (root / 'originals/probe.txt').stat().st_size == original_before['bytes']
with (root / 'originals/probe.txt').open('rb') as original:
    assert hashlib.file_digest(original, 'sha256').hexdigest() == original_before['sha256']
assert hashlib.sha256((root / 'report-export/memory-report.pdf').read_bytes()).hexdigest() == material['pdfSha256']
db = sqlite3.connect((root / 'reader.sqlite').as_uri()+'?mode=ro', uri=True)
try:
    expected_schema=26 if root.name.startswith('bandu-full-v044-') else 25 if root.name.startswith(('bandu-full-v041-','bandu-full-v043-')) else 24 if root.name.startswith('bandu-full-v040-') else 23 if root.name.startswith('bandu-full-v039-') else 22 if root.name.startswith('bandu-full-v038-') else 21 if root.name.startswith(('bandu-full-v034-', 'bandu-full-v035-', 'bandu-full-v036-', 'bandu-full-v037-', 'bandu-full-v038-', 'bandu-full-v039-', 'bandu-full-v040-', 'bandu-full-v041-', 'bandu-full-v043-')) else 20 if root.name.startswith('bandu-full-v033-') else 19 if root.name.startswith(('bandu-full-v031-', 'bandu-full-v032-')) else 18
    assert db.execute('PRAGMA user_version').fetchone() == (expected_schema,)
    if costs:
        assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts WHERE reported_input IS NOT NULL OR reported_output IS NOT NULL OR reported_cached_input IS NOT NULL OR pricing_json IS NOT NULL').fetchone()==(0,)
    if ideas:
        assert db.execute('SELECT COUNT(*) FROM ideas').fetchone()==(10000,)
        assert db.execute('SELECT COUNT(*) FROM idea_revisions').fetchone()==(10020,)
        assert db.execute('SELECT MIN(length(body)),MAX(length(body)) FROM ideas').fetchone()==(ideas['bodyUnits'],ideas['bodyUnits'])
        assert db.execute('SELECT MIN(length(body)),MAX(length(body)) FROM idea_revisions').fetchone()==(ideas['bodyUnits'],ideas['bodyUnits'])
        assert db.execute('SELECT title,length(body),deleted FROM ideas WHERE id=?',(ideas['selectedIdea'],)).fetchone()==('循环编辑 19',ideas['bodyUnits'],0)
        assert db.execute('SELECT COUNT(*) FROM idea_revisions WHERE idea_id=?',(ideas['selectedIdea'],)).fetchone()==(21,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    assert db.execute('SELECT COUNT(*) FROM books').fetchone() == (1000,)
    assert db.execute('SELECT COUNT(*) FROM ai_explanations').fetchone() == (1001,)
    assert db.execute('SELECT COUNT(*) FROM ai_usage_attempts').fetchone() == (10000,)
    assert db.execute('SELECT COUNT(*) FROM reading_marks').fetchone() == (5000,)
    job = db.execute('SELECT prepared,status,units,total_segments FROM analysis_jobs WHERE id=?', (preparation['jobId'],)).fetchone()
    assert job == (1, 'paused', 20000000, preparation['segments'])
    segments = iter(db.execute('SELECT ordinal,start,end,source_hash,status FROM analysis_segments WHERE job_id=? ORDER BY ordinal', (preparation['jobId'],)))
    current = next(segments, None)
    pending = b''
    base = 0
    digest = hashlib.sha256()
    checked = 0
    for start, body in db.execute('SELECT start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'):
        digest.update(body.encode('utf-8'))
        assert start == base + len(pending)//2
        pending += body.encode('utf-16-le')
        while current is not None and current[2] <= base + len(pending)//2:
            ordinal, a, z, expected, state = current
            assert ordinal == checked and a == base and state in ('pending', 'skipped', 'complete')
            if state == 'complete':
                assert [a, z] == material['explicitSyntheticReadRange']
            data = pending[:(z-a)*2].decode('utf-16-le')
            assert hashlib.sha256(data.encode('utf-8')).hexdigest() == expected
            pending = pending[(z-a)*2:]
            base = z
            checked += 1
            current = next(segments, None)
    assert current is None and not pending and base == 20000000
    assert checked == preparation['segments']
    assert db.execute("SELECT COUNT(*) FROM analysis_segments WHERE job_id=? AND status='complete'", (preparation['jobId'],)).fetchone() == (1,)
    assert digest.hexdigest() == preparation['canonicalSha256Utf8']
    assert db.execute("SELECT COUNT(*) FROM report_versions WHERE status='complete'").fetchone() == (1,)
    assert db.execute('SELECT COUNT(*) FROM read_ranges WHERE end-start>=20000000').fetchone() == (0,)
    if admission:
        other = admission['job']
        assert other != preparation['jobId']
        assert db.execute('SELECT mode,prepared,status,total_segments FROM analysis_jobs WHERE id=?', (other,)).fetchone() == ('asRead', 1, 'paused', preparation['segments'])
        assert db.execute("SELECT COUNT(*) FROM analysis_segments WHERE job_id=? AND status NOT IN ('pending','skipped')", (other,)).fetchone() == (0,)
        assert db.execute('SELECT COUNT(*) FROM analysis_outputs o JOIN analysis_segments s ON s.id=o.segment_id WHERE s.job_id=?', (other,)).fetchone() == (0,)
        for a, b in [(other, preparation['jobId']), (preparation['jobId'], other)]:
            assert db.execute('''SELECT ordinal,start,end,source_hash FROM analysis_segments WHERE job_id=?
                EXCEPT SELECT ordinal,start,end,source_hash FROM analysis_segments WHERE job_id=?''', (a,b)).fetchone() is None
        admitted = [db.execute('SELECT start,end,status FROM analysis_segments WHERE id=? AND job_id=?', (s, other)).fetchone() for s in admission['admittedSegmentIds']]
        assert admitted[0][0] == 0 and admitted[0][1] == admitted[1][0] and admitted[1][1] == 3000
        assert all(s[2] == 'pending' for s in admitted)
    if chapter_editor:
        revision = db.execute('SELECT revision FROM analysis_settings WHERE book_id=1').fetchone()[0]
        assert revision == chapter_editor['analysisRevisionAfter']
        expected_titles = [r[0] for r in db.execute('SELECT start FROM chapters WHERE book_id=1 AND start<3000 ORDER BY ordinal LIMIT 100')]
        assert expected_titles == chapter_editor['visibleTitleStarts']
    if palette:
        revision = db.execute('SELECT revision FROM analysis_settings WHERE book_id=1').fetchone()[0]
        assert revision == palette['analysisRevisionAfter']
        config = json.loads(db.execute('SELECT config FROM reading_options WHERE book_id=1').fetchone()[0])
        assert config['foreground'] == config['background'] == 0 and config['firstLineIndent'] == -1
        assert config['experience']['autoEnabled'] is False and config['textFilters'] == []
finally:
    db.close()
samples = list(csv.DictReader((root / 'process-memory.csv').open(encoding='utf-8-sig')))
phases = report['phases']
if fallback:
    for cycle in range(4):
        for state in ('open','closed'):
            match=[p for p in phases if p['name']==f'fallback-topic-{state}-{cycle}']
            assert len(match)==1 and match[0]['companionTopicPages']==(1 if state=='open' else 0)
if access:
    for cycle in range(4):
        for state in ('scoped','complete','revoked','closed'):
            match=[p for p in phases if p['name']==f'report-{state}-{cycle}']
            assert len(match)==1 and match[0]['reportResultPages']==(0 if state=='closed' else 1)
names = [p['name'] for p in phases]
if notes:
    for kind in ('epub-note-open-', 'epub-note-closed-'):
        assert [n for n in names if n.startswith(kind)]==[f'{kind}{n}' for n in range(4)]
    assert all(p['epubNotePages']==1 for p in phases if p['name'].startswith('epub-note-open-'))
    assert all(p['epubNotePages']==0 for p in phases if p['name'].startswith('epub-note-closed-'))
if costs:
    for kind in ('usage-cost-open-', 'usage-cost-closed-'):
        assert [n for n in names if n.startswith(kind)]==[f'{kind}{n}' for n in range(4)]
    assert all(p['mountedUsageRows']<=30 for p in phases if p['name'].startswith('usage-cost-open-'))
    assert all(p['mountedUsageRows']==0 for p in phases if p['name'].startswith('usage-cost-closed-'))
if configuration:
    for kind in ('api-prompts-open-', 'api-models-open-', 'api-config-closed-'):
        assert [n for n in names if n.startswith(kind)]==[f'{kind}{n}' for n in range(4)]
tail_visits = [name for name in names if name.startswith('history-scrolled-tail-')]
if args.require_long_answer_tail:
    assert tail_visits == [f'history-scrolled-tail-{n}' for n in (0,cycles//2-1,cycles-1)]
if admission:
    assert all(name in names for name in ('as-read-admission-prepared', 'as-read-admission-complete', 'as-read-admission-reader-return'))
if chapter_editor:
    assert all(name in names for name in ('chapter-editor-open', 'chapter-title-dialog-open', 'chapter-editor-reader-return'))
if palette:
    assert all(name in names for name in ('palette-preferences-open', 'palette-night-reader', 'palette-restored-reader'))
for name in ('analysis-prepared-0', 'report-results', 'report-export-before', 'report-export-complete', 'book-chat-history', 'report-chat-reader-return', 'shelf-idle'):
    assert name in names, name
assert sum(n.startswith('shelf-return-') for n in names) == cycles
assert sum(n.startswith('reader-') and not n.startswith('reader-open-') for n in names) == cycles*jumps_per_cycle
if ideas:
    assert sum(n.startswith('idea-editor-open-') for n in names)==20
    assert sum(n.startswith('idea-editor-closed-') for n in names)==20
    assert all(name in names for name in ('ideas-seeded','ideas-library-open','ideas-reader-return'))
    assert all(p['ideaEditorPages']==1 for p in phases if p['name'].startswith('idea-editor-open-'))
    assert all(p['ideaEditorPages']==0 for p in phases if p['name'].startswith('idea-editor-closed-'))
summary_edits = None
if args.require_summary_edits:
    from verify_summary_edits_memory import audit_summary_edits
    summary_edits = audit_summary_edits(root,report)
closed = []
for phase in phases:
    if phase['name'].startswith('shelf-return-'):
        closest = min(samples, key=lambda s: abs(int(s['utcMs']) - phase['utcMs']))
        closed.append(int(closest['privateCommitBytes'])/1048576)
result = {'verified': True, 'realApiRequests': 0, 'completeAppRelease': True,
          'fullBookUnits': 20000000, 'preparedSegments': checked,
          'canonicalSha256Utf8': digest.hexdigest(), 'readCycles': cycles, 'jumps': cycles*jumps_per_cycle,
          'originalFilePreserved': True,
          'originalFingerprintCapturedBeforeThisRun': captured_before_run,
          'originalFingerprintReference': str(fingerprint),
          'syntheticReportNotModelGenerated': True, 'pdfBytes': material['pdfBytes'],
          'osPeakWorkingSetMiB': process['osPeakWorkingSetMiB'],
          'osPeakPrivateCommitMiB': process['osPeakPrivateCommitMiB'],
          'private250MiBTargetMet': process['osPeakPrivateCommitMiB'] <= 250,
          'closedWarmMedianMiB': statistics.median(closed[2:10]),
          'closedLastTenMedianMiB': statistics.median(closed[-10:]),
          'closedLastTenSampleCount':len(closed[-10:]),
          'closedLastTenMinMiB': min(closed[-10:]), 'closedLastTenMaxMiB': max(closed[-10:]),
          'maxMountedReaderSurfaces': max(p['readerSurfaces'] for p in phases),
          'maxSavedHighlightRanges': max(p['savedHighlightRanges'] for p in phases),
          'longAnswerTailVisits': len(tail_visits),
          'asReadAdmissionPreparedSegments': admission['preparedSegments'] if admission else None,
          'asReadAdmissionBatch': len(admission['admittedSegmentIds']) if admission else None,
          'chapterEditorPreviewVerified': chapter_editor is not None,
          'paletteAndRestoreVerified': palette is not None,
          'ideaManagementVerified':ideas is not None,
          'apiConfigurationVerified':configuration is not None,
          'usageCostVerified':costs is not None,
          'auxiliaryNotesVerified':notes is not None,
          'reportAccessVerified':access is not None,
          'fallbackVerified':fallback is not None,
          'markdownVerified':markdown is not None,
          'markdownEvidence':markdown,
          'localFontEvidence':local_font,
          'originalIdentityEvidence':original_identity,
          'summaryEditsEvidence':summary_edits,
          'phases': len(phases), 'observedChildProcesses': 0,
          'limits': 'Hidden warm-up frames, seeded local output, no forced GC. Not Android PSS, physical gestures, integrated-GPU/FPS or long-duration certification.'}
args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
