"""Publish delivery metadata only after all frozen-source and package gates pass."""
import hashlib
import json
from pathlib import Path
import re

root = Path(__file__).resolve().parent.parent
build = Path('D:/codex-toolchains/builds/bandu-build-v026-1750')
assert root.drive.upper() == 'D:' and root.name == 'bandu-build-v055-source'
artifacts = root / 'artifacts'

def read(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))

def write_new(path, value):
    assert not path.exists(), path
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2), encoding='utf-8')

log = (artifacts / 'tests-v055-full-pdf.log').read_text(encoding='utf-8-sig')
passed = re.findall(r'(\d+):(\d+) \+(\d+): All tests passed!', log)
assert passed and 'Some tests failed.' not in log
minutes, seconds, count = map(int, passed[-1])
assert count == 1197
static = read(artifacts / 'analyze-v055-pdf-final.json')
assert static['verified'] and static['diagnosticFiles'] == 482 and not static['diagnostics']
frozen = [read(artifacts / name) for name in [
    'source-v055-pre-full-pdf.json', 'source-v055-post-full-pdf.json',
    'source-v055-pre-native-r5.json', 'source-v055-memory-contexts-r6.json',
    'source-v055-pre-normal.json',
]]
assert all(item['files'] == frozen[0]['files'] for item in frozen)
assert len(frozen[0]['files']) == 245
native = read(artifacts / 'native-v055-context-r5-audit.json')
review = read(artifacts / 'native-v055-context-r5-reviewed.json')
assert native['verified'] and native['realApiRequests'] == 0
assert native['removedContextRetainedInRevision'] and native['frozenNotesAndPerBookPolicies']
assert review['verified'] and review['screenshots'] == native['screenshots'] and len(review['screenshots']) == 4
memory = read(artifacts / 'memory-v055-contexts-r6-audit.json')
assert memory['verified'] and memory['perBookLiveOrSavedBoundaryChecked']
assert memory['private250MiBTargetMet'] and memory['realApiRequests'] == 0
assert memory['sourceUnits'] == 20000000 and memory['initialAttachments'] == 160
assert memory['phases'] == 36 and memory['syntheticRequests'] == 8
assert read(artifacts / 'memory-v055-r6-preserved-after-normal.json')['verified']
parity = read(artifacts / 'native-v055-production-parity-r6.json')
assert parity['normalApplicationCodeUnchanged'] and not parity['changedDiagnosticFiles']
assert 'APK 0.55.0/55 release: identity, certificate, platform and all five ELF alignments verified.' in (build / 'artifacts/verify-v055-apk.log').read_text(encoding='utf-8-sig')
package = read(build / 'artifacts/package-v055-final-verification.json')
assert package['verified'] and package['version'] == '0.55.0' and package['build'] == 55
assert package['windowsEntry'] == 'lib/main.dart' and package['androidMode'] == 'release'
assert package['currentBuildMatches'] and package['diagnosticEntryExcluded']
assert len(package['files']) == 2
for item in package['files']:
    path = build / 'dist' / item['file']
    assert path.is_file() and path.stat().st_size == item['bytes'] and item['noPrivateFilesOrKeyPatterns']
    with path.open('rb') as stream:
        assert hashlib.file_digest(stream, 'sha256').hexdigest() == item['sha256']
source = read(artifacts / 'source-evidence-v055-final/source-manifest.json')
assert source['verified'] and source['frozenRuntimeFiles'] == 245 and not source['privateFilesIncluded']
assert all(source['files'][name] == digest for name, digest in frozen[0]['files'].items())
for name, digest in source['files'].items():
    path = root / name
    assert hashlib.sha256(path.read_bytes()).hexdigest() == digest, name
pending = [
    'Old-source and AI-result selective cleanup with affected-reference preview',
    'Selective restore skip/replace/copy and ID/embedded-JSON remapping',
    'Final frozen requirement traceability audit and integrated verification',
]
delivery = {
    'version': '0.55.0+55', 'schema': 29, 'delivered': True, 'completeV1': False,
    'fullTests': {'passed': count, 'failed': 0, 'elapsedSeconds': minutes * 60 + seconds,
                  'runtimeInputsUnchanged': True},
    'static': {'files': 482, 'issues': 0}, 'runtimeFiles': 245,
    'preservedSourceFiles': len(source['files']),
    'sourceEvidence': str(artifacts / 'source-evidence-v055-final/source-manifest.json'),
    'nativeAudit': str(artifacts / 'native-v055-context-r5-audit.json'),
    'memoryAudit': str(artifacts / 'memory-v055-contexts-r6-audit.json'),
    'memoryPreservationAudit': str(artifacts / 'memory-v055-r6-preserved-after-normal.json'),
    'packages': package['files'],
    'packageVerification': str(build / 'artifacts/package-v055-final-verification.json'),
    'physicalAndroidDeferred': True, 'pending': pending,
}
remaining = read(build / 'artifacts/remaining-v1-v054.json')
remaining['pending'] = pending
remaining['statusVersion'] = '0.55 delivered; cleanup, selective restore and final V1 audit continue'
remaining['completedSince042'].append('0.55 bounded removable original/AI contexts, draft read protection, per-source cross-book summary and PDF bookmark scope; 1197 full tests, native and Release memory, both packages verified')
for parent in [artifacts, build / 'artifacts']:
    write_new(parent / 'stage-v055-delivered.json', delivery)
    write_new(parent / 'remaining-v1-v055.json', remaining)
print(json.dumps({'verified': True, 'delivered': True, 'version': '0.55.0+55',
                  'completeV1': False, 'packages': package['files']}))
