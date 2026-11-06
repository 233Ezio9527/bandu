"""Record 0.56 delivery only after the final evidence and package gates pass.

Run deliberately after review; importing this module never publishes a stage.
The 250 MiB private-commit goal is a soft target, recorded as a warning when
missed. Missing or failed functional, provenance, visual and package evidence
continues to prevent delivery.
"""
import csv
import datetime
import hashlib
import json
from pathlib import Path
import re
import zipfile


ROOT = Path(__file__).resolve().parent.parent
BUILD = Path('D:/codex-toolchains/builds/bandu-build-v056-validation-r1')
ARTIFACTS = ROOT / 'artifacts'
VERSION = '0.56.0+56'
RUNTIME_COUNT = 257
BINARY_PREFIX = 'build/windows/x64/runner/Release/'
SCREENSHOTS = {
    name + '.png' for name in (
        'generated-preview', 'generated-confirm-cancelled',
        'generated-stale-rejected', 'generated-complete',
        'source-preview-20m', 'source-confirm-cancelled',
        'source-stale-rejected', 'source-complete-metadata',
    )
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def safe_child(parent, name):
    require(isinstance(name, str) and name, 'Empty evidence member path')
    require('\\' not in name and ':' not in name, f'Nonportable member: {name}')
    require(not set(name.split('/')) & {'', '.', '..'}, f'Unsafe member: {name}')
    path = parent.joinpath(*name.split('/'))
    require(not path.is_symlink() and path.resolve().is_relative_to(parent.resolve()),
            f'Evidence member escapes its root: {name}')
    return path


def screenshot_hashes(value):
    require(isinstance(value, dict) and set(value) == SCREENSHOTS,
            'Eight final native screenshots are required')
    hashes = {}
    for name, item in value.items():
        sha = item.get('sha256') if isinstance(item, dict) else item
        require(isinstance(sha, str) and re.fullmatch('[0-9a-f]{64}', sha),
                f'Invalid screenshot digest: {name}')
        hashes[name] = sha
    return hashes


def main():
    require(ROOT.drive.upper() == 'D:' and ROOT.name == 'bandu-build-v056-source',
            'Run only from the owned 0.56 authoring tree')
    require(BUILD.is_dir() and (BUILD / 'artifacts').is_dir(),
            'Final isolated build tree is missing')
    for tree in (ROOT, BUILD):
        require(re.search(r'^version:\s*' + re.escape(VERSION) + r'\s*$',
                          (tree / 'pubspec.yaml').read_text(encoding='utf-8'), re.M),
                f'Wrong version: {tree}')
    evidence = {}

    def read_text(path):
        require(path.is_file(), f'Required final evidence is missing: {path}')
        evidence[str(path.resolve())] = digest(path)
        return path.read_text(encoding='utf-8-sig')

    def read(path):
        return json.loads(read_text(path))

    # Only the completed final run may supply the count. Earlier interrupted or
    # failed runs are retained separately and cannot be combined into a pass.
    test_path = ARTIFACTS / 'tests-v056-full-r3.log'
    log = re.sub(r'\x1b\[[0-9;]*m', '', read_text(test_path))
    passed = re.findall(r'(?m)^\s*((?:\d+:)?\d{2}:\d{2})\s+\+(\d+)\s*:\s*All tests passed!\s*$', log)
    require(passed and 'Some tests failed.' not in log and '[E]' not in log
            and not re.search(r'\+\d+\s+-[1-9]\d*', log),
            'Final full regression must finish successfully without failures')
    elapsed, count = passed[-1]
    count = int(count)
    require(count > 0, 'The final regression contains no passing tests')
    elapsed_seconds = 0
    for part in elapsed.split(':'):
        elapsed_seconds = elapsed_seconds * 60 + int(part)
    static_path = ARTIFACTS / 'analyze-v056-final-r8.json'
    static = read(static_path)
    require(static['verified'] is True and static['fatalIncludesInfos'] is True
            and static['diagnostics'] == [] and isinstance(static['diagnosticFiles'], int)
            and static['diagnosticFiles'] > 0,
            'Final static analysis must pass, including informational diagnostics')

    pre = read(ARTIFACTS / 'source-v056-pre-full-r3.json')
    post = read(ARTIFACTS / 'source-v056-post-full-r3.json')
    build_source = read(ARTIFACTS / 'source-v056-validation-r1.json')
    frozen = pre['files']
    require(pre['verified'] and post['verified'] and build_source['verified']
            and pre['sourceOnly'] and post['sourceOnly'] and build_source['sourceOnly']
            and pre['version'] == post['version'] == build_source['version'] == VERSION
            and post['files'] == build_source['files'] == frozen
            and len(frozen) == RUNTIME_COUNT,
            'Full tests and the isolated native/normal build require identical frozen runtime files')
    for name, expected in frozen.items():
        require(digest(safe_child(ROOT, name)) == expected
                and digest(safe_child(BUILD, name)) == expected,
                f'Current authoring/build runtime changed: {name}')

    memory_sources = read(ARTIFACTS / 'memory-v056-cleanup-r2-sources.json')
    binaries_path = ARTIFACTS / 'memory-v056-cleanup-r2-binaries.json'
    binaries = read(binaries_path)
    require(memory_sources['sourceOnly'] and memory_sources['referenceSourceVerified']
            and memory_sources['entry'] == 'lib/full_app_diagnostics_main.dart'
            and memory_sources['files'] == frozen and binaries['sourceAndBinariesVerified']
            and not binaries['sourceOnly'] and binaries['entry'] == memory_sources['entry'],
            'Release memory source/binary provenance is incomplete')
    memory_root = Path(binaries['library']).resolve()
    require(memory_root == Path(memory_sources['library']).resolve()
            == Path('D:/codex-toolchains/benchmarks/bandu-full-v056-cleanup-r2').resolve(),
            'Unexpected preserved memory run')
    runtime_from_binaries = {name: sha for name, sha in binaries['files'].items()
                             if not name.startswith(BINARY_PREFIX)}
    require(runtime_from_binaries == frozen, 'Sealed memory runtime differs from final runtime')
    binary_entries = {name: sha for name, sha in binaries['files'].items()
                      if name.startswith(BINARY_PREFIX)}
    require(BINARY_PREFIX + 'data/app.so' in binary_entries
            and BINARY_PREFIX + 'bandu_reader.exe' in binary_entries,
            'Sealed Release executable and Dart AOT binary are required')
    for name, expected in binaries['files'].items():
        path = (safe_child(memory_root / 'binaries', name[len(BINARY_PREFIX):])
                if name.startswith(BINARY_PREFIX) else safe_child(memory_root / 'sources', name))
        require(digest(path) == expected, f'Preserved measured file changed: {name}')

    memory_path = ARTIFACTS / 'memory-v056-cleanup-r2-audit.json'
    memory = read(memory_path)
    require(memory['verified'] and memory['kind'] == 'memory' and memory['schema'] == 30
            and Path(memory['root']).resolve() == memory_root
            and memory['realApiRequests'] == memory['newSyntheticRequests'] == 0
            and memory['oldSourceUnitsBefore'] == 20000000
            and memory['currentCanonicalAndOriginalPreserved']
            and memory['oldImmutableReferencesAndPersonalRecordsPreserved']
            and memory['inspectedRestoreNotActivated'] and memory['backup']['credentialsExcluded'],
            'Release memory workload or independent data/backup audit failed')
    memory_report = read(memory_root / 'report.json')
    require(memory_report['verified'] and memory_report['contentCleanupVerified']
            and memory_report['attemptedRequests'] == 0
            and memory_report['libraryClosedBeforeReport'], 'Wrong or incomplete Release workload')
    memory_csv = memory_root / 'process-memory.csv'
    evidence[str(memory_csv)] = digest(memory_csv)
    with memory_csv.open(encoding='utf-8-sig', newline='') as stream:
        rows = list(csv.DictReader(stream))
    os_memory = memory['osMemory']
    require(len(rows) == os_memory['samples'] and len(rows) >= 100
            and len(memory_report['phases']) == os_memory['phases'] == 26
            and all(int(row['observedChildren']) == 0 for row in rows),
            'Release memory sampling coverage or process contract changed')
    for column, field in (
        ('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'),
        ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'),
        ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB'),
    ):
        require(abs(max(int(row[column]) for row in rows) / 1048576 - os_memory[field]) < 0.00001,
                f'Independent memory audit no longer matches CSV: {field}')
    require(os_memory['privateCommitSoftTargetMiB'] == 250
            and os_memory['privateCommitSoftTargetMet']
            == (os_memory['osPeakPrivateCommitMiB'] <= 250), 'Memory target was misreported')
    warnings = []
    if not os_memory['privateCommitSoftTargetMet']:
        warnings.append({
            'code': 'private_commit_soft_target_not_met',
            'targetMiB': 250, 'osPeakPrivateCommitMiB': os_memory['osPeakPrivateCommitMiB'],
            'sampledPeakPrivateCommitMiB': os_memory['peakPrivateCommitMiB'],
            'message': 'The OS lifetime private-commit peak exceeded the 250 MiB soft target. '
                       'The target is not met; successful functional checks do not change that result.',
            'releaseBlocking': False,
        })

    native_path = ARTIFACTS / 'native-v056-cleanup-r1-audit.json'
    review_path = ARTIFACTS / 'native-v056-cleanup-r1-reviewed.json'
    native, review = read(native_path), read(review_path)
    require(native['verified'] and native['kind'] == 'native' and native['schema'] == 30
            and native['visualReviewRequired'] and native['realApiRequests'] == 0
            and native['newSyntheticRequests'] == 0
            and native['currentCanonicalAndOriginalPreserved']
            and native['oldImmutableReferencesAndPersonalRecordsPreserved']
            and native['inspectedRestoreNotActivated'] and native['backup']['credentialsExcluded'],
            'Native cleanup and independent data/backup audit must pass')
    native_root = Path(native['root']).resolve()
    require(native_root.parent == (BUILD / 'artifacts/integration').resolve()
            and native_root.name.startswith('content-cleanup-v056-'), 'Unexpected native run')
    require(review['verified'] and Path(review['root']).resolve() == native_root
            and (review.get('visualInspectionCompleted') is True
                 or review.get('allEightScreenshotsReviewed') is True),
            'Final screenshots need an explicit completed visual-review record')
    native_hashes = screenshot_hashes(native['screenshots'])
    require(screenshot_hashes(review['screenshots']) == native_hashes,
            'Native screenshots differ from the images actually reviewed')
    for name, expected in native_hashes.items():
        require(digest(safe_child(native_root, name)) == expected,
                f'Reviewed native screenshot changed: {name}')

    package_path = BUILD / 'artifacts/package-v056-final-verification.json'
    package = read(package_path)
    require(package['verified'] and package['version'] == '0.56.0' and package['build'] == 56
            and package['windowsEntry'] == 'lib/main.dart' and package['androidMode'] == 'release',
            'The final package audit must verify both normal-entry Release packages')
    for field in ('currentBuildMatches', 'diagnosticEntryExcluded',
                  'androidFlutterAssetsAndNativeMappingsVerified', 'windowsBundledNativeMappingsVerified',
                  'alternateDisplayLauncherVerified', 'enoughConvertLicenseIncluded',
                  'cryptographyLicenseIncluded', 'reportFontAssetsAndLicenseMatchSource'):
        require(package[field] is True, f'Package gate failed: {field}')
    require('APK 0.56.0/56 release: identity, certificate, platform and all five ELF alignments verified.'
            in read_text(BUILD / 'artifacts/verify-v056-apk.log'),
            'Final Android identity/signature/platform/ELF and ZIP checks have not passed')
    expected_packages = {'bandu-prototype-0.56.0-windows-x64.zip',
                         'bandu-prototype-0.56.0-android-arm64-release.apk'}
    require(len(package['files']) == 2
            and {item['file'] for item in package['files']} == expected_packages,
            'Both final package identities are required')
    for item in package['files']:
        path = safe_child(BUILD / 'dist', item['file'])
        require(item['noPrivateFilesOrKeyPatterns'] is True and path.is_file()
                and path.stat().st_size == item['bytes'] and digest(path) == item['sha256'],
                f'Final package bytes or private-content scan mismatch: {item["file"]}')
    normal_aot = BUILD / (BINARY_PREFIX + 'data/app.so')
    require(digest(normal_aot) != binary_entries[BINARY_PREFIX + 'data/app.so'],
            'A diagnostic Dart entry cannot be delivered')
    windows_zip = BUILD / 'dist/bandu-prototype-0.56.0-windows-x64.zip'
    with zipfile.ZipFile(windows_zip) as archive:
        with archive.open('bandu-prototype-0.56.0-windows-x64/data/app.so') as stream:
            require(hashlib.file_digest(stream, 'sha256').hexdigest() == digest(normal_aot),
                    'Windows package differs from the final normal build')
    apk = BUILD / 'dist/bandu-prototype-0.56.0-android-arm64-release.apk'
    require(digest(apk) == digest(BUILD / 'build/app/outputs/flutter-apk/app-release.apk'),
            'Android package differs from the verified final build')

    source_folder = ARTIFACTS / 'source-evidence-v056-final'
    source_path = source_folder / 'source-manifest.json'
    source = read(source_path)
    require(source['verified'] and source['privateFilesIncluded'] is False
            and source['frozenRuntimeFiles'] == RUNTIME_COUNT
            and set(frozen) <= source['files'].keys()
            and all(source['files'][name] == expected for name, expected in frozen.items()),
            'Credential-free preserved final source evidence is incomplete')
    secret = re.compile(rb'\bsk-[A-Za-z0-9_-]{20,}')
    for name, expected in source['files'].items():
        parts = set(name.lower().split('/'))
        basename = name.rsplit('/', 1)[-1].lower()
        require(not parts & {'secrets', 'originals', 'benchmarks', '.git', '.dart_tool', 'build'}
                and basename not in {'local.properties', 'key.properties', 'debug.keystore'}
                and not basename.startswith('.env')
                and not basename.endswith(('.jks', '.keystore', '.sqlite', '.sqlite3', '.db')),
                f'Private or generated file entered source evidence: {name}')
        current, preserved = safe_child(ROOT, name), safe_child(source_folder, name)
        require(digest(current) == digest(preserved) == expected,
                f'Current/preserved final source changed: {name}')
        with preserved.open('rb') as stream:
            overlap = b''
            while chunk := stream.read(1048576):
                require(not secret.search(overlap + chunk),
                        f'Credential-like token in preserved source: {name}')
                overlap = chunk[-256:]

    pending = [
        'Selective restore skip/replace/copy and ID/embedded-JSON remapping',
        'Final frozen requirement traceability audit and integrated verification',
    ]
    remaining = read(Path('D:/codex-toolchains/authoring/bandu-build-v055-source/artifacts/remaining-v1-v055.json'))
    remaining.update(completeV1=False, pending=pending,
                     statusVersion='0.56 delivered; selective restore and final V1 audit continue')
    remaining['completedSince042'].append(
        f'0.56 selective old-source and AI-result cleanup, bounded affected-reference preview, '
        f'retained personal records and cleanup-aware backup; {count} full tests, native, '
        f'Release workload and both packages verified; 250 MiB private-commit soft target not met'
        if warnings else
        f'0.56 selective old-source and AI-result cleanup, bounded affected-reference preview, '
        f'retained personal records and cleanup-aware backup; {count} full tests, native, '
        f'Release workload and both packages verified')
    remaining['deliveryWarnings'] = warnings
    delivery = {
        'version': VERSION, 'schema': 30, 'delivered': True, 'completeV1': False,
        'finalizedAtUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'fullTests': {'passed': count, 'failed': 0, 'elapsedSeconds': elapsed_seconds,
                      'log': str(test_path), 'runtimeInputsUnchanged': True},
        'static': {'files': static['diagnosticFiles'], 'issues': 0, 'audit': str(static_path)},
        'runtimeFiles': len(frozen), 'preservedSourceFiles': len(source['files']),
        'sourceEvidence': str(source_path), 'nativeAudit': str(native_path),
        'nativeVisualReview': str(review_path), 'nativeScreenshotHashes': native_hashes,
        'memoryAudit': str(memory_path), 'memorySourceManifest': str(ARTIFACTS / 'memory-v056-cleanup-r2-sources.json'),
        'memoryBinaryManifest': str(binaries_path), 'preservedMemoryFilesRehashed': len(binaries['files']),
        'osMemory': os_memory, 'deliveryWarnings': warnings,
        'packages': package['files'], 'packageDirectory': str(BUILD / 'dist'),
        'packageVerification': str(package_path), 'evidenceSha256': evidence,
        'physicalAndroidDeferred': True, 'pending': pending,
        'limitations': [memory['limits'], native['limits']],
    }
    # All reads and checks precede the first write. Never overwrite a completed
    # stage or write delivered=True merely because some evidence is pending.
    outputs = [(parent / name, value) for parent in (ARTIFACTS, BUILD / 'artifacts')
               for name, value in (('stage-v056-delivered.json', delivery),
                                   ('remaining-v1-v056.json', remaining))]
    require(all(not path.exists() for path, _ in outputs),
            'A final stage already exists; preserve it and investigate instead of overwriting')
    for path, value in outputs:
        with path.open('x', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=False, indent=2)
            stream.write('\n')
    print(json.dumps({'verified': True, 'delivered': True, 'version': VERSION,
                      'completeV1': False, 'fullTestsPassed': count,
                      'deliveryWarnings': warnings, 'packages': package['files']}, ensure_ascii=False))


if __name__ == '__main__':
    main()
