"""Audit the owned v058 native fixture from bytes/SQLite, independently of flags.

This does not perform a visual review or prove a second OS process launch.
The screenshots are authenticated here for the separate human/model review.
"""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import struct
import tempfile


SHOTS = {
    'dependency-blocked', 'replace-confirm-cancelled', 'copy-review',
    'stale-review-refused', 'merge-prepared', 'reopened-merged-shelf',
    'reopened-imported-reader',
}
PROFILE = 'synthetic-native057'
AUTHOR = Path('D:/codex-toolchains/authoring/bandu-build-v058-source')
BUILD = Path('D:/codex-toolchains/builds/bandu-build-v058-validation-r1')
DIAGNOSTICS = Path('D:/codex-toolchains/builds/bandu-build-v058-diagnostics-r1')
WORKSPACE = Path('C:/Users/Admin/Documents/ChatGPT/伴读')


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def canonical(path):
    """Reject spelling through an alias, junction or symlink, not just escape."""
    path = Path(os.path.abspath(path))
    resolved = path.resolve(strict=True)
    require(os.path.normcase(str(path)) == os.path.normcase(str(resolved)),
            f'Non-canonical or linked path: {path}')
    for entry in [path, *path.parents]:
        require(not entry.is_symlink(), f'Linked ancestor: {entry}')
        if hasattr(entry, 'is_junction'):
            require(not entry.is_junction(), f'Junction ancestor: {entry}')
    return resolved


def owned(root, value, *, exists=True):
    path = Path(os.path.abspath(value))
    require(path.is_relative_to(root), f'Path outside native fixture: {path}')
    if exists:
        return canonical(path)
    canonical(path.parent)
    return path


def digest(path):
    with Path(path).open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def load(path):
    return json.loads(Path(path).read_text(encoding='utf-8-sig'))


def database(path):
    db = sqlite3.connect(canonical(path).as_uri() + '?mode=ro', uri=True)
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA query_only=ON')
    db.execute('PRAGMA trusted_schema=OFF')
    db.execute('PRAGMA cache_size=-4096')
    require(db.execute('PRAGMA integrity_check').fetchone()[0] == 'ok',
            f'Corrupt database: {path}')
    require(not db.execute('PRAGMA foreign_key_check').fetchall(),
            f'Foreign-key violation: {path}')
    return db


def rows(db, sql, args=()):
    return [dict(row) for row in db.execute(sql, args)]


def one(db, sql, args=()):
    found = rows(db, sql, args)
    require(len(found) == 1, f'Expected one row: {sql} {args}')
    return found[0]


def scalar(db, sql, args=()):
    return next(iter(one(db, sql, args).values()))


def archive(path, extracted_db):
    """Verify all envelope bytes and extract only its small DB to owned temp."""
    evidence = []
    with path.open('rb') as source:
        require(source.read(8) == b'BANDU01\n', 'Wrong archive magic')

        def header():
            raw = source.read(4)
            require(len(raw) == 4, 'Missing/truncated archive header or footer')
            length = struct.unpack('<I', raw)[0]
            require(2 <= length <= 8192, 'Invalid archive header length')
            value = source.read(length)
            require(len(value) == length, 'Truncated archive JSON')
            return json.loads(value)

        metadata = header()
        require(metadata['format'] == 'bandu-library' and metadata['version'] == 1,
                'Expected ordinary complete backup')
        require(metadata['secrets'] is False and metadata['schema'] == 32,
                'Wrong schema or credentials in native fixture archive')
        require(metadata['books'] == 3 and metadata['logicalBooks'] == 2,
                'Archive source/version count mismatch')
        names = set()
        while True:
            item = header()
            if 'end' in item:
                require(item['end'] == len(names) and not source.read(1),
                        'Wrong archive footer or trailing bytes')
                break
            name, length = item['name'], item['length']
            require(name not in names and
                    (name == 'reader.sqlite' or re.fullmatch(r'originals/[1-9][0-9]*\.txt', name)),
                    f'Unexpected archive entry: {name}')
            require(type(length) is int and 0 <= length <= 64 * 1024 * 1024,
                    f'Unexpected native fixture payload size: {name}')
            names.add(name)
            sha = hashlib.sha256()
            destination = extracted_db.open('wb') if name == 'reader.sqlite' else None
            try:
                remaining = length
                while remaining:
                    chunk = source.read(min(65536, remaining))
                    require(bool(chunk), f'Truncated archive payload: {name}')
                    remaining -= len(chunk)
                    sha.update(chunk)
                    if destination is not None:
                        destination.write(chunk)
            finally:
                if destination is not None:
                    destination.close()
            require(sha.hexdigest() == item['sha256'], f'Archive SHA mismatch: {name}')
            evidence.append(dict(item))
        require('reader.sqlite' in names and len(names) == 3,
                'Removed old source must be omitted, both live sources retained')
    return metadata, evidence


def primary_keys(db, table):
    info = list(db.execute(f'PRAGMA table_info("{table}")'))
    return [row['name'] for row in sorted(info, key=lambda row: row['pk']) if row['pk']]


def compare_local(local, merged, active):
    """Every canonical local row survives, with only managed paths relocated."""
    counts = {}
    skip = {'file_cleanup', 'recall_chunks', 'recall_state',
            'analysis_search', 'analysis_search_state'}
    for entry in local.execute("SELECT name,sql FROM sqlite_master WHERE type='table' ORDER BY name"):
        table = entry['name']
        if table.startswith(('sqlite_', 'recall_fts', 'analysis_fts')) or table in skip:
            continue
        require(re.fullmatch(r'[a-z_]+', table) is not None, 'Unexpected table name')
        source_rows = rows(local, f'SELECT * FROM "{table}" LIMIT 10001')
        require(len(source_rows) <= 10000, 'Native fixture no longer bounded')
        keys = primary_keys(local, table)
        require(bool(keys), f'Missing canonical primary key: {table}')
        for source in source_rows:
            target = one(merged, f'SELECT * FROM "{table}" WHERE ' +
                         ' AND '.join(f'"{key}" IS ?' for key in keys),
                         [source[key] for key in keys])
            expected = dict(source)
            if table == 'books':
                expected['path'] = str(active / 'originals' /
                                       f"{source['id']}{Path(source['path']).suffix.lower()}")
            for column in {'pdf_documents': ['source_path'],
                           'chapter_undo_meta': ['source_path']}.get(table, []):
                if expected[column]:
                    source_book = one(local, 'SELECT path FROM books WHERE id=?', [source['book_id']])
                    require(expected[column] == source_book['path'], 'Unexpected alternate source path')
                    expected[column] = str(active / 'originals' /
                                           f"{source['book_id']}{Path(expected[column]).suffix.lower()}")
            require(target == expected, f'Local canonical row changed: {table} {source}')
        counts[table] = len(source_rows)
    return counts


def remap_settings(value, profiles):
    value = json.loads(json.dumps(value))
    for key in ['profileId', 'fallbackProfileId']:
        if value.get(key) is not None:
            value[key] = profiles[value[key]]
    for route in value.get('taskRoutes', {}).values():
        if route.get('profileId') is not None:
            route['profileId'] = profiles[route['profileId']]
    return value


def verify_imported_profile(source, imported, mapped_id):
    # RestoreRowCodec rewrites live api_profiles identities and clears only the
    # imported default flag, preserving the existing local interface default.
    # Historical snapshots are checked separately and retain their own values.
    expected = {**source, 'id': mapped_id, 'isDefault': False}
    require(imported.get('isDefault') is False and
            json.dumps(imported, sort_keys=True, separators=(',', ':')) ==
            json.dumps(expected, sort_keys=True, separators=(',', ':')),
            'Imported profile settings changed')


def remap_note_snapshot(value, books, notes):
    value = json.loads(json.dumps(value))
    if 'id' in value:
        value['id'] = notes[value['id']]
    if 'book' in value:
        value['book'] = books[value['book']]
    require(value.get('explanation') is None, 'Fixture unexpectedly gained an AI attachment')
    for attachment in value.get('attachments', []):
        attachment['book'] = books[attachment['book']]
        require(attachment.get('explanation') is None, 'Unexpected AI attachment identity')
    return value


def audit(native_root, output):
    root = canonical(native_root)
    parents = [path / 'artifacts' / 'integration' for path in [AUTHOR, BUILD, DIAGNOSTICS, WORKSPACE]]
    require(root.parent in parents and root.name.startswith('selective-restore-v058-'),
            'Not an explicitly owned native v058 fixture')
    output = Path(os.path.abspath(output))
    require(output.parent in [path / 'artifacts' for path in [AUTHOR, BUILD, DIAGNOSTICS, WORKSPACE]],
            'Audit output must be in an owned project artifacts directory')
    canonical(output.parent)
    require(not output.exists(), 'Audit outputs are append-only; choose a new name')
    result, fixture = load(root / 'result.json'), load(root / 'fixture.json')
    require(result['input'] == fixture and fixture['syntheticOnly'] is True,
            'Fixture/result input disagreement')
    require(result['version'] == '0.58.0' and result['schema'] == 32,
            'Wrong native version/schema')
    require(result['realApiRequests'] == result['offlineRequests'] ==
            result['newRequestsDuringRestore'] == 0, 'Unexpected request activity')
    require(result['secondOperatingSystemProcessLaunchTested'] is False,
            'This scenario only reopens app/store in the same OS process')
    require(result['nativeFilePickerReplacedWithOwnedFixture'] is True,
            'Native picker boundary must remain explicit')
    local_root, incoming_root = owned(root, fixture['localRoot']), owned(root, fixture['incomingRoot'])
    require(local_root == root / 'local' and incoming_root == root / 'incoming',
            'Wrong fixture library roots')
    backup_file = owned(root, fixture['archive'])
    require(digest(backup_file) == fixture['archiveSha256'] and
            backup_file.stat().st_size == fixture['archiveBytes'], 'Archive bytes changed')
    before_path = owned(root, result['localSnapshotBeforeFinalReview'])
    merged_path = owned(root, result['preparedMergedSnapshot'])
    require(before_path == root / 'local-before-final-review.sqlite' and
            merged_path == root / 'prepared-merged.sqlite', 'Wrong snapshot evidence paths')
    require(digest(before_path) == result['localSnapshotSha256'], 'Pre-review snapshot changed')
    require(digest(merged_path) == result['preparedMergedSha256'], 'Prepared snapshot changed')
    active = owned(root, result['activeLibrary'])
    require(active.parent == local_root / 'restored-libraries' and
            re.fullmatch(r'restore-[A-Za-z0-9_-]{1,64}', active.name), 'Invalid activated library')
    activation_dir = canonical(local_root / 'library-activations')
    markers = list(activation_dir.iterdir())
    require(len(markers) == 1 and re.fullmatch(r'[0-9]{1,19}\.json', markers[0].name),
            'Cancellation/stale review must not publish additional activation markers')
    canonical(markers[0])
    require(load(markers[0]) == {'library': active.name}, 'Marker did not activate the audited library')
    shot_evidence = {}
    require(set(result['screenshots']) == SHOTS, 'Incomplete/unexpected screenshot sequence')
    for name in sorted(SHOTS):
        declared = result['screenshots'][name]
        file = owned(root, declared['path'])
        require(file == root / f'{name}.png', 'Wrong screenshot filename')
        require(file.stat().st_size == declared['bytes'] and digest(file) == declared['sha256'],
                f'Screenshot bytes changed: {name}')
        with file.open('rb') as source:
            header = source.read(24)
        require(header[:8] == b'\x89PNG\r\n\x1a\n' and header[12:16] == b'IHDR', 'Not a PNG')
        width, height = struct.unpack('>II', header[16:24])
        require(width >= 320 and height >= 200, 'Screenshot dimensions unexpectedly small')
        shot_evidence[name] = {'path': str(file), 'sha256': digest(file),
                               'bytes': file.stat().st_size, 'width': width, 'height': height}
    stages = load(root / 'native-stages.json')
    require(stages and all(stage['state'] in ['begin', 'complete'] for stage in stages),
            'Native stage failed or missing')
    require([stage['ms'] for stage in stages] == sorted(stage['ms'] for stage in stages),
            'Stage timestamps are not monotonic')
    for name in SHOTS:
        require(sum(s['name'] == f'screenshot-{name}' and s['state'] == 'complete' for s in stages) == 1,
                f'Screenshot stage not completed once: {name}')

    with tempfile.TemporaryDirectory(prefix='native-audit-v058-', dir=output.parent) as temporary:
        extracted = Path(temporary) / 'archive.sqlite'
        meta, entry_evidence = archive(backup_file, extracted)
        with closing(database(extracted)) as archived, closing(database(before_path)) as before, \
                closing(database(merged_path)) as merged, closing(database(active / 'reader.sqlite')) as reopened:
            for db in [archived, before, merged, reopened]:
                require(scalar(db, 'PRAGMA user_version') == 32, 'Wrong SQLite schema')
            require(not archived.execute("SELECT 1 FROM sqlite_master WHERE type IN ('trigger','view')").fetchall(),
                    'Portable archive includes executable SQL')
            require(scalar(before, 'SELECT count(*) FROM books') == 2 and
                    scalar(before, 'SELECT count(*) FROM ideas') == 3, 'Wrong pre-review local fixture')
            require(scalar(merged, 'SELECT count(*) FROM books') == 5 and
                    scalar(merged, 'SELECT count(*) FROM book_families') == 4 and
                    scalar(merged, 'SELECT count(*) FROM ideas') == 5, 'Merged selections incomplete')
            require(scalar(reopened, 'SELECT count(*) FROM books') == 5 and
                    scalar(reopened, 'SELECT count(*) FROM ideas') == 5, 'Reopened library differs from prepared data')
            local_counts = compare_local(before, merged, active)
            book_map = {}
            old_fingerprints = rows(archived, 'SELECT * FROM original_fingerprints ORDER BY book_id')
            for fingerprint in old_fingerprints:
                matches = rows(merged, 'SELECT * FROM original_fingerprints WHERE sha256=? AND bytes=? AND format=?',
                               [fingerprint['sha256'], fingerprint['bytes'], fingerprint['format']])
                require(len(matches) == 1, 'Ambiguous copied source fingerprint')
                new_id = matches[0]['book_id']
                require(new_id != fingerprint['book_id'] and
                        not before.execute('SELECT 1 FROM books WHERE id=?', [new_id]).fetchall(),
                        'Copy reused an existing identity')
                require({**fingerprint, 'book_id': new_id} == matches[0], 'Copied source fingerprint changed')
                book_map[fingerprint['book_id']] = new_id
            require(set(book_map) == {fixture['old'], fixture['current'], fixture['dependency']},
                    'Not all immutable source versions were mapped')
            new_old, new_current, new_dependency = [book_map[fixture[name]] for name in ['old', 'current', 'dependency']]
            family_map = {}
            for version in rows(archived, 'SELECT * FROM book_versions ORDER BY book_id'):
                target = one(merged, 'SELECT * FROM book_versions WHERE book_id=?', [book_map[version['book_id']]])
                family_map.setdefault(version['family_id'], target['family_id'])
                expected = {**version, 'book_id': book_map[version['book_id']],
                            'family_id': family_map[version['family_id']],
                            'parent_book_id': book_map.get(version['parent_book_id'])}
                require(target == expected, 'Source revision/parent/creation changed')
            for family in rows(archived, 'SELECT * FROM book_families ORDER BY id'):
                require(one(merged, 'SELECT * FROM book_families WHERE id=?', [family_map[family['id']]]) ==
                        {'id': family_map[family['id']], 'current_book_id': book_map[family['current_book_id']]},
                        'Family current source changed')
            removed = one(archived, 'SELECT * FROM removed_sources')
            require(removed['book_id'] == fixture['old'], 'Unexpected removed source')
            require(one(merged, 'SELECT * FROM removed_sources') == {**removed, 'book_id': new_old},
                    'Removal marker changed')
            require(not (active / 'originals' / f'{new_old}.txt').exists(), 'Removed old original was resurrected')
            require(scalar(merged, 'SELECT count(*) FROM blocks WHERE book_id=?', [new_old]) == 0,
                    'Removed old canonical text was resurrected')
            require(not (incoming_root / 'secrets').exists(), 'Fixture incoming credentials unexpected')
            original_evidence = []
            for book in rows(merged, 'SELECT * FROM books ORDER BY id'):
                path = owned(root, book['path'], exists=book['id'] != new_old)
                require(path.parent == active / 'originals', 'Original outside activated managed storage')
                if book['id'] == new_old:
                    continue
                fingerprint = one(merged, 'SELECT * FROM original_fingerprints WHERE book_id=?', [book['id']])
                require(path.stat().st_size == fingerprint['bytes'] and digest(path) == fingerprint['sha256'],
                        'Physical original does not match preserved identity')
                position, sha = 0, hashlib.sha256()
                for block in merged.execute('SELECT start,body FROM blocks WHERE book_id=? ORDER BY ordinal', [book['id']]):
                    require(block['start'] == position, 'Canonical blocks have a gap/overlap')
                    position += len(block['body'].encode('utf-16-le')) // 2
                    sha.update(block['body'].encode('utf-8'))
                require(position == book['units'] and sha.hexdigest() == fingerprint['sha256'],
                        'Canonical text differs from exact physical original')
                original_evidence.append({'book': book['id'], 'path': str(path),
                                          'bytes': path.stat().st_size, 'sha256': digest(path), 'units': position})
            profile_map = {}
            for old_book in [fixture['current'], fixture['dependency']]:
                source_settings = json.loads(scalar(archived, 'SELECT config FROM companion_settings WHERE book_id=?', [old_book]))
                target_settings = json.loads(scalar(merged, 'SELECT config FROM companion_settings WHERE book_id=?', [book_map[old_book]]))
                profile_map[source_settings['profileId']] = target_settings['profileId']
                require(target_settings['profileId'] != PROFILE, 'Imported profile implicitly bound to local credential')
                require(target_settings == remap_settings(source_settings, profile_map), 'Imported settings changed')
            imported_profile = profile_map[PROFILE]
            source_profile = json.loads(scalar(archived, 'SELECT config FROM api_profiles WHERE id=?', [PROFILE]))
            verify_imported_profile(source_profile, json.loads(scalar(
                merged, 'SELECT config FROM api_profiles WHERE id=?', [imported_profile])), imported_profile)
            local_cipher = owned(root, str(local_root / 'secrets' / f'{PROFILE}.secret'))
            copied_cipher = owned(root, str(active / 'secrets' / f'{PROFILE}.secret'))
            require(digest(local_cipher) == digest(copied_cipher) == fixture['localCipherSha256'],
                    'Local OS ciphertext was not preserved exactly')
            require(not (active / 'secrets' / f'{imported_profile}.secret').exists(), 'Imported profile acquired a credential')
            note_map = {}
            for note in rows(archived, 'SELECT * FROM ideas ORDER BY id'):
                target = one(merged, 'SELECT * FROM ideas WHERE body=? AND book_id=?', [note['body'], book_map[note['book_id']]])
                require(target['id'] != note['id'], 'Copied note reused colliding identity')
                note_map[note['id']] = target['id']
                expected = {**note, 'id': target['id'], 'book_id': book_map[note['book_id']]}
                expected['attachments'] = json.loads(expected['attachments'])
                for item in expected['attachments']:
                    item['book'] = book_map[item['book']]
                actual = {**target, 'attachments': json.loads(target['attachments'])}
                require(actual == expected, 'Note text/context/coordinate identity changed')
            source_run = one(archived, 'SELECT * FROM idea_runs')
            copied_run = one(merged, 'SELECT * FROM idea_runs')
            require(copied_run['book_id'] == new_current and copied_run['status'] == 'paused', 'Restored AI run not paused')
            expected_run = {**source_run, 'id': copied_run['id'], 'book_id': new_current, 'status': 'paused'}
            snapshot = json.loads(source_run['snapshot'])
            snapshot['ids'] = [note_map[n] for n in snapshot['ids']]
            snapshot['notes'] = [remap_note_snapshot(n, book_map, note_map) for n in snapshot['notes']]
            for book in snapshot['sourceBooks']:
                book['book'] = book_map[book['book']]
                book['settings'] = remap_settings(book['settings'], profile_map)
            expected_run['snapshot'] = snapshot
            expected_run['settings'] = remap_settings(json.loads(source_run['settings']), profile_map)
            actual_run = {**copied_run, 'snapshot': json.loads(copied_run['snapshot']), 'settings': json.loads(copied_run['settings'])}
            require(actual_run == expected_run, 'Typed frozen summary payload/mapping changed')
            edit = one(archived, 'SELECT * FROM idea_summary_edits')
            target_edit = one(merged, 'SELECT * FROM idea_summary_edits')
            require(target_edit == {**edit, 'id': target_edit['id'], 'run_id': copied_run['id']}, 'Manual summary version changed')
            for draft in rows(archived, 'SELECT * FROM idea_drafts ORDER BY name'):
                if draft['name'].startswith('summary-edit:'):
                    name = f"summary-edit:{copied_run['id']}"
                    require(scalar(merged, 'SELECT body FROM idea_drafts WHERE name=?', [name]) == draft['body'], 'Manual summary draft changed')
                else:
                    require(draft['name'] == f"new:{fixture['current']}:0", 'Unexpected fixture draft kind')
                    value = json.loads(draft['body'])
                    value['context'] = remap_note_snapshot(value['context'], book_map, note_map)
                    actual = json.loads(scalar(merged, 'SELECT body FROM idea_drafts WHERE name=?', [f'new:{new_current}:0']))
                    require(actual == value, 'Typed note draft context changed')
            late_id = result['lateLocalNotePreserved']
            require(one(merged, 'SELECT * FROM ideas WHERE id=?', [late_id]) ==
                    one(before, 'SELECT * FROM ideas WHERE id=?', [late_id]), 'Late saved local note lost')
            require(scalar(merged, 'SELECT count(*) FROM ai_usage_attempts') == 2 and
                    scalar(merged, 'SELECT sum(reported_total) FROM ai_usage_attempts') == 78,
                    'Historical requests duplicated or lost')
            old_usage = one(before, 'SELECT * FROM ai_usage_attempts')
            require(one(merged, 'SELECT * FROM ai_usage_attempts WHERE id=?', [old_usage['id']]) == old_usage,
                    'Local historical usage row changed')
            incoming_usage = one(archived, 'SELECT * FROM ai_usage_attempts')
            imported_usage = one(merged, 'SELECT * FROM ai_usage_attempts WHERE id<>?', [old_usage['id']])
            require(imported_usage['book_id'] == new_current and imported_usage['profile_id'] == imported_profile,
                    'Imported usage ownership/profile association wrong')
            for key in incoming_usage:
                if key not in {'id', 'book_id', 'profile_id', 'call_id'}:
                    require(imported_usage[key] == incoming_usage[key], f'Imported historical usage changed: {key}')
            origin = one(merged, 'SELECT * FROM restore_usage_origins WHERE attempt_id=?', [imported_usage['id']])
            require(origin['archive_sha256'] == fixture['archiveSha256'] and
                    origin['source_call_id'] == incoming_usage['call_id'] and
                    origin['source_attempt'] == incoming_usage['attempt'], 'Historical call provenance wrong')
            require(scalar(merged, 'SELECT count(*) FROM file_cleanup') == 0 and
                    scalar(merged, 'SELECT count(*) FROM ai_explanations') == 0 and
                    scalar(merged, 'SELECT count(*) FROM analysis_jobs') == 0,
                    'Unexpected deletion queue or automatic AI work')
            evidence = {
                'verified': True, 'kind': 'independent-v058-native-selective-restore-audit',
                'nativeRoot': str(root), 'archiveSha256': fixture['archiveSha256'],
                'archiveMetadata': meta, 'archiveEntries': entry_evidence,
                'localSnapshotSha256': digest(before_path), 'preparedMergedSha256': digest(merged_path),
                'preservedLocalCanonicalRowsByTable': local_counts,
                'bookIdentityMap': book_map, 'familyIdentityMap': family_map, 'noteIdentityMap': note_map,
                'sourceVersionChainsVerified': True, 'removedOldOriginalAbsent': True,
                'typedSummaryAndDraftsVerified': True, 'manualSummaryVersionAndDraftVerified': True,
                'exactPhysicalAndCanonicalOriginals': original_evidence,
                'activationMarkerCount': 1, 'activeLibrary': str(active),
                'localCiphertextSha256': digest(copied_cipher), 'importedProfile': imported_profile,
                'importedProfileCredentialAbsent': True, 'plainCredentialsRead': False,
                'historicalCanonicalAttempts': 2, 'historicalReportedTotal': 78,
                'localUsageByteValuesUnchanged': True, 'importedUsagePayloadAndProvenanceVerified': True,
                'screenshots': shot_evidence, 'screenshotsVisuallyReviewed': False,
                'sameProcessAppStoreReopen': True, 'secondOperatingSystemProcessLaunchProven': False,
                'nativeFilePickerExercised': False, 'realApiRequests': 0,
                'doesNotProveCompleteV1': True,
            }
    output.write_text(json.dumps(evidence, ensure_ascii=False, indent=2), encoding='utf-8')
    return evidence


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--native-root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    arguments = parser.parse_args()
    evidence = audit(arguments.native_root, arguments.output)
    print(json.dumps({'verified': evidence['verified'], 'books': len(evidence['exactPhysicalAndCanonicalOriginals']),
                      'screenshots': len(evidence['screenshots']), 'visualReviewPending': True}))
