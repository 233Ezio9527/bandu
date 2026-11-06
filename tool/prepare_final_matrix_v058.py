"""Prepare the original91-clause final evidence register, never accept a release.

Run again into NEW output files after any runtime repair changes its freeze.
Pending gates are intentionally empty: preparation/source search is not proof.
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
from pathlib import Path
import re

from source_manifest_inputs import source_inputs


ROOT = Path(__file__).resolve().parent.parent
CORPUS = Path('C:/Users/Admin/Documents/ChatGPT/伴读/artifacts/requirements/approved-baseline-corpus.json')
HISTORY = CORPUS.with_name('approved-history.json')
CORPUS_SHA = 'e7fb6d10ecc6706eaac3e31e765122388a83bbaa1c897ae4d4a1762053c12cf6'
HISTORY_SHA = '3ba2cd562d320df226232af42e62c4cdaa9d1b69adae1e171d16abc912a93a5e'


def digest(path: Path) -> str:
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def load(path: Path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


def original(corpus: dict, ref: str) -> str:
    match = re.fullmatch(r'(initialBlocks|architectureInitialBlocks)\[(\d+)\]', ref)
    if match:
        return corpus[match[1]][int(match[2])]
    if ref.startswith('amendment:'):
        return corpus['latestAmendmentsByBlockId'][ref[10:]]['markdown']
    if ref == 'insertion[1]':
        return corpus['insertions'][1]['operation']['markdown']
    raise ValueError(f'Unresolved authoritative requirement reference: {ref}')


def evidence(path: Path) -> dict:
    return {'path': str(path.resolve()), 'sha256': digest(path), 'bytes': path.stat().st_size}


def pending(kind: str, checks: list[str], **extra) -> dict:
    return {'required': True, 'status': 'pending', 'kind': kind, 'verified': False,
            'evidence': [], 'requiredChecks': checks, **extra}


def gate_contract() -> dict:
    gates = {
        'sourceFreeze': pending('exact_runtime_inventory', [
            'Final source_inputs inventory exactly equals authoring and ordinary/diagnostic build mirrors',
            'Pre-full-suite, post-full-suite, post-ordinary-build and post-Android manifests equal',
            'No result from a superseded runtime freeze is promoted to final proof']),
        'static': pending('complete_dart_static_analysis', [
            'All current Dart production/test/integration files analyzed; fatal infos enabled; diagnostics empty',
            'Analyzed file hashes retained and final runtime freeze bound']),
        'fullRegression': pending('full_flutter_suite', [
            'Terminal exit0, All tests passed, no failures; full suite without selected targets',
            'No missing-file/load/compile or aborted log relabelled green',
            'At least the complete previously observed1713 test cases retained, unless individually justified additions/removals are independently reviewed',
            'PDFium environment configured so nine avoidable PDF skips are not accepted; existing Windows file-symlink privilege skip disclosed']),
        'upgradeBackupData': pending('exact_schema32_data_restore_upgrade', [
            'Real pre32 upgrade fixtures preserve source/canonical coordinates and all existing data',
            'Full and skip/replace/copy restore SQL+embedded-JSON/file graph correctness, no automatic merge/work/key import',
            'No-key restore explicit fill/bind/request Main workflow, old ciphertext preserved',
            'Snapshot-associated file protection, source removals, branches/drafts/personal records/history/usage retained']),
        'nativeCore': pending('actual_windows_app_and_independent_audit', [
            'Actual frozen completion-core, markdown-source, restored-api scenarios finish',
            'Independent originals/canonical/SQLite/ledger checks, exactly12+3+5 screenshots',
            'Integration source and runtime provenance bound; mocks/warm-up input disclosed']),
        'nativeSelectiveRestore': pending('actual_windows_selective_restore', [
            'Actual frozen restore review/skip/replace/copy/cancel/stale/activation/app-store-reopen workflow',
            'Independent original bytes, full typed identities, local preservation and no-key/no-autowork audit',
            'Exactly7 screenshots; same-process versus second OS process claim distinguished']),
        'nativePdfNavigation': pending('actual_windows_pdf_source_return', [
            'Actual fourth completion-target scenario uses native PDFium and ordinary Main source/return controls',
            'Transient highlight expires without changing selection, saved marks, source position or reader identity; early return clears highlight',
            'Independent fixed-PDF hashes, complete8-page canonical/index/quote/zero-usage and unread-gap checks in before/after/closed databases',
            'Exactly3 PDF screenshots and raw viewport/paint/selection observations reviewed; revoke-after-SQLite-await blocks stale native adoption']),
        'visualReview': pending('human_visual_inspection', [
            'Every20 core/Markdown/API+3 PDF-navigation+7 selective native frame opened and inspected',
            'Review records bind each screenshot path+SHA and describe relevant visible states',
            'PNG format/dimension checks alone never count as visual review']),
        'textMemory30': pending('independent_complete_app_release_text_memory', [
            'New pressure fixture actually10000 books,20000000 UTF16 units,20000 synthetic chapters,1000 complete AI histories',
            'Thirty UI open/close cycles,90 distant jumps, long output scroll and preserved exact data independently audited',
            'OS working/private/lifetime peaks, child-process scope and closed-cycle trend reported; no forced GC/trim',
            'Native PDF import preview and cover crop disposal in first/last UI cycles verified; no real API work']),
        'restoreMemory4': pending('independent_complete_app_release_large_restore', [
            'Four complete-app selective restore cycles with20M original and1000 generated bodies compared exactly',
            'No activation publication or automatic AI; preserved exact source+diagnostic binaries',
            'OS peaks and soft250MiB outcome reported honestly']),
        'comicMemory30': pending('independent_complete_app_release_comic', [
            'Actual ordinary~500MB/1000pages and pressure~2GB/10000pages encoded images, not padding-only',
            'Thirty complete-app read/close cycles, distant jumps/all modes, import/cancel/data integrity and release verified',
            'OS/process-family scope, peaks/trends and mixed versus isolated workload limits explicit']),
        'pdfMemory30': pending('independent_complete_app_release_pdf', [
            'Actual ordinary~300MB/~500pages and pressure~2GB/10000pages mixed/vector/image PDF sources, recorded exact sizes/resolutions',
            'A larger ordinary fixture may be reported explicitly; it does not establish a separate500page-only memory number',
            'Thirty complete-app read/close cycles/modes/zoom, independent canonical/glyph/source checks and bounded resources',
            'Import/index/cancel and all original bytes intact; OS peaks/trends and no OCR disclosed']),
        'scaleMatrix': pending('regular_and_pressure_workload_matrix', [
            'Original sample rows all covered, exact actual units/pages/bytes/resolution/shared resources recorded',
            'Regular1000books/3Mnovel/~500MB1000pagecomic/~300MB500pagePDF',
            'Pressure10000books/20M~20kchapters/~2GB10000pagecomic+PDF',
            'Progress/cancellation/consistent data demonstrated; size targets never silently made import caps']),
        'ordinaryPerformance': pending('ordinary_binary_real_input_measurement', [
            'lib/main.dart ordinary Release full bundle hashes pinned before/after measurements',
            'Actual OS input and displayed-pixel/operator evidence; no hidden callback substitute',
            'Process cold start to interactive shelf, reopen to interactive reader, actual page input to new content',
            'Median/P95/peak/sample counts, foreground/cache/device conditions; import/network separate',
            'DWM/raster timing batch and conservative-bound limitations retained; frame callbacks are not photons/FPS',
            '3s/2s/100ms outcomes explicitly classified; an excessive upper bound alone cannot prove exact physical latency missed']),
        'foregroundFramesAndBoundaryCpu': pending('named_engineering_measurements', [
            'ADR0001 bounded-reader-paging line118 retains independent boundary-algorithm CPU timing and foreground FPS as separate measurement work',
            'Use a disclosed real foreground reading workload, complete interval/sample scope and frame/jank definitions',
            'Sparse first20/input-adjacent frame callbacks and hidden warm-up frames cannot stand in for whole-session FPS',
            'Measure synchronous boundary work separately with a truthful wall/CPU clock label; no invented numerical FPS pass threshold']),
        'integratedGpuQualification': pending('original_target_hardware_qualification', [
            'Ordinary Windows10x64 integrated-GPU target remains in scope',
            'Actual tested CPU/GPU/OS/renderer and qualification coverage disclosed',
            'Current GTX1070 evidence must not be labelled a physical integrated-GPU test',
            'If qualification remains unproved, keep it open; only an explicit user decision may defer it']),
        'packages': pending('ordinary_windows_and_same_certificate_android', [
            'Ordinary0.58.0+58 x64 PE Windows Release ZIP exact file match, AOT, bundled CRT and no private data',
            'Android release58/version0.58.0/min29/target36/ARM64 only/nondebuggable/same pinned certificate',
            'ZIP integrity/alignment and every five native ELF16KiB alignment verified',
            'Final package hashes/sizes and postAndroid source parity independently checked']),
        'sourceBinaryPreservation': pending('immutable_public_source_and_actual_binary_evidence', [
            'All final runtime inputs and public source/tests/tool/docs preserved with independently rehashed manifests',
            'Each diagnostic run exact entry/build/source/actual binary seal matches final runtime inventory',
            'Preserved diagnostic binaries rechecked after ordinary build so rebuilds cannot overwrite evidence',
            'Signing keys/vault/plaintext credentials/user data excluded']),
        'firstProviderValidation': {
            'required': True, 'status': 'historical_requirement_supported_pending_final_linkage',
            'verified': False, 'kind': 'original_first_platform_historical_real_evidence',
            'evidence': [], 'requiredChecks': [
                'Original first DeepSeek provider validation proven by approved historical real evidence',
                'Historical artifacts and consent source rehashed; final058 protocol/guard regression linked',
                'No claim that historical run certifies current058 provider availability/pricing/latency',
                'No extra paid live call required merely to repeat already satisfied first-platform clause']},
    }
    return gates


def prepare(runtime_manifest: Path, matrix_output: Path, gates_output: Path) -> None:
    assert ROOT.name == 'bandu-build-v058-source'
    assert digest(CORPUS) == CORPUS_SHA and digest(HISTORY) == HISTORY_SHA
    for output in [matrix_output, gates_output]:
        assert output.resolve().parent == (ROOT / 'artifacts').resolve() and not output.exists()
    corpus = load(CORPUS)
    previous = ROOT / 'artifacts/v1-scope-audit-candidate-r2.json'
    register = load(previous)
    assert len(register['requirements']) == len({r['id'] for r in register['requirements']}) == 91
    frozen = load(runtime_manifest)
    current = {p.relative_to(ROOT).as_posix(): digest(p) for p in source_inputs(ROOT)}
    differences = [name for name in sorted(set(current) | set(frozen['files']))
                   if current.get(name) != frozen['files'].get(name)]
    gates = gate_contract()
    requirements = []
    for row in register['requirements']:
        refs = row['sourceRefs']
        clauses = [{'ref': ref, 'text': original(corpus, ref),
                    'sha256Utf8': hashlib.sha256(original(corpus, ref).encode('utf-8')).hexdigest()}
                   for ref in refs]
        requirements.append({'id': row['id'], 'requirement': row['requirement'], 'sourceRefs': refs,
                             'originalClauses': clauses,
                             'priorIndependentReview': row['independentReview'],
                             'finalAssessment': {'status': 'pending_final_evidence', 'implemented': None,
                                                 'verified': False, 'reason': '', 'evidence': [],
                                                 'unclosedClauses': [], 'physicalAndroidDeferredClauses': []}})
    now = datetime.datetime.now(datetime.timezone.utc).isoformat()
    common = {'version': '0.58.0+58', 'schema': 32, 'completeV1': False,
              'finalAcceptance': False, 'scopeReduced': False, 'createdUtc': now,
              'runtimeManifest': evidence(runtime_manifest),
              'runtimeMatchesAtPreparation': not differences,
              'runtimeDifferencesAtPreparation': differences,
              'sourceAuthority': {'corpus': evidence(CORPUS), 'history': evidence(HISTORY)}}
    matrix = {**common, 'format': 'bandu-v058-final91-matrix-preparation',
              'requirementCount': 91, 'original91Register': evidence(previous),
              'requirements': requirements,
              'performanceInterpretation': {
                  'latencyGoalSourceRef': 'insertion[1]',
                  'latencyOriginalText': '常规样本的目标为启动到书架可操作约 3 秒内，再次打开已导入小说约 2 秒内，正常翻页约 100 毫秒内。',
                  'latencyGoals': {'shelfMs': 3000, 'reopenMs': 2000, 'pageMs': 100},
                  'measurementMandatory': True, 'numericalGoalsNotAlreadyAchievedGuarantees': True,
                  'allowedOutcomes': ['met_by_qualified_upper_bound', 'directly_measured_miss',
                                      'not_established_upper_bound_exceeds_goal', 'not_measured'],
                  'notMeasuredCannotCloseMeasurementGate': True,
                  'fpsNumericThresholdInApprovedCorpusOrHistory': None,
                  'fpsClaim': 'No numerical FPS criterion was found in authoritative corpus/history; do not invent one or promote frame callbacks into FPS proof.',
                  'namedEngineeringMeasurements': {
                      'source': evidence(ROOT / 'docs/architecture/adr-0001-bounded-reader-paging.md'),
                      'lineAtInspection': 118,
                      'exactText': '本轮验证完整操作与内存，边界算法的独立 CPU 耗时和前台 FPS 仍需专项测量，不把后台诊断当作该项证明。',
                      'numericFpsThreshold': None,
                      'measurementNotSilentlyDropped': True},
                  'softMemorySourceRef': 'architectureInitialBlocks[17]',
                  'softMemoryOriginalText': original(corpus, 'architectureInitialBlocks[17]'),
                  'hardPrototypeGateSourceRef': 'architectureInitialBlocks[19]',
                  'hardPrototypeOriginalText': original(corpus, 'architectureInitialBlocks[19]'),
                  'hardGatesRemainHard': True},
              'allowedDeferral': {'physicalAndroidOnly': True,
                                  'authority': 'Explicit prior user agreement retained in the active thread objective',
                                  'doesNotProveSafTouchFontsLifecyclePss': True,
                                  'otherHardwareOrFunctionalDeferralsAutomaticallyAllowed': False},
              'gateRegister': str(gates_output.resolve())}
    contract = {**common, 'format': 'bandu-v058-final-gate-evidence-preparation',
                'allRequiredGatesVerified': False, 'gates': gates,
                'fillRules': ['Fill only after inspecting actual completed evidence; retain failure/partial runs.',
                              'Every evidence item requires actual absolute path+SHA256 and the same final runtime identity.',
                              'verified booleans/search hits alone are not sufficient; inspect original assertions and raw results.',
                              'No completion record may be written while any required gate or original clause is pending/unproved.']}
    matrix_output.write_text(json.dumps(matrix, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    gates_output.write_text(json.dumps(contract, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(json.dumps({'prepared': True, 'requirements': 91, 'requiredGates': len(gates),
                      'runtimeMatches': not differences, 'runtimeDifferences': differences,
                      'completeV1': False, 'matrix': str(matrix_output), 'gates': str(gates_output)}))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runtime-manifest', type=Path, required=True)
    parser.add_argument('--matrix-output', type=Path, required=True)
    parser.add_argument('--gates-output', type=Path, required=True)
    args = parser.parse_args()
    prepare(args.runtime_manifest, args.matrix_output, args.gates_output)
