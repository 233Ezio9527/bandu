"""Independently audit owned v0.56 cleanup databases, archive and OS samples.

The application's JSON records locate evidence; SQLite and archive bytes are
checked separately. This audit never opens the installed application's library.
"""
import argparse
from contextlib import closing
import csv
import hashlib
import json
from pathlib import Path, PureWindowsPath
import sqlite3
import struct
import tempfile


SOURCE_SHA = '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
SOURCE_BYTES = 56800000
SOURCE_UNITS = 20000000
SEED_SOURCE = Path('D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954/originals/navigation-20m.txt')
CURRENT_MEMORY = '第一章 合成小新版\n\n这份新版原文继续保留，旧版引用不能自动改指到这里。'
CURRENT_NATIVE = '第一章 新版\n\n银狐在新版河岸等候旅人。\n\n这是独立保留的当前原文。'
SCREENSHOTS = ['generated-preview', 'generated-confirm-cancelled',
               'generated-stale-rejected', 'generated-complete',
               'source-preview-20m', 'source-confirm-cancelled',
               'source-stale-rejected', 'source-complete-metadata']
PAYLOAD_TABLES = ['blocks', 'epub_runs', 'epub_format',
                  'epub_chapter_documents', 'epub_chapter_documents_undo',
                  'epub_links', 'epub_navigation', 'epub_anchors',
                  'epub_navigation_state', 'epub_documents', 'markdown_blocks',
                  'markdown_assets', 'markdown_format', 'comic_pages',
                  'pdf_pages', 'pdf_documents', 'recall_chunks', 'recall_state']


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def load(path):
    return json.loads(path.read_text(encoding='utf-8-sig'))


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def within(root, recorded):
    """Resolve the diagnostic's R: alias without accessing unrelated paths."""
    parts = PureWindowsPath(recorded).parts
    require(parts.count(root.name) == 1, f'Path does not identify this run: {recorded}')
    suffix = parts[parts.index(root.name) + 1:]
    require(suffix and all(s not in ('.', '..') and ':' not in s for s in suffix),
            'Unsafe diagnostic path')
    path = root.joinpath(*suffix).resolve()
    require(path.is_relative_to(root), 'Diagnostic path escapes owned root')
    return path


def read_db(path):
    require(path.is_file(), f'Missing database: {path}')
    db = sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)
    db.row_factory = sqlite3.Row
    db.execute('PRAGMA query_only=ON')
    db.execute('PRAGMA cache_size=-4096')
    return db


def one(db, query, args=()):
    rows = db.execute(query, args).fetchall()
    require(len(rows) == 1, f'Expected one row: {query}')
    return rows[0]


def utf16(text):
    return len(text.encode('utf-16-le')) // 2


def table_digest(db, table):
    """Order by every column so WITHOUT ROWID and ordinary tables both work."""
    columns = [r[1] for r in db.execute(f'PRAGMA table_info("{table}")')]
    require(columns, f'Missing table {table}')
    order = ','.join('"' + c + '"' for c in columns)
    state, count = hashlib.sha256(), 0
    for row in db.execute(f'SELECT * FROM "{table}" ORDER BY {order}'):
        encoded = json.dumps(list(row), ensure_ascii=False, separators=(',', ':'),
                             default=lambda v: {'bytes': bytes(v).hex()}).encode('utf-8')
        state.update(struct.pack('<Q', len(encoded)))
        state.update(encoded)
        count += 1
    return {'rows': count, 'sha256': state.hexdigest()}


def check_database(path, root, result, memory, source_excerpt, portable=False):
    old, current = (1 if memory else result['oldBookId']), result['currentBookId']
    expected_ids = list(range(921, 1001)) if memory else [result['explanationId']]
    current_text = CURRENT_MEMORY if memory else CURRENT_NATIVE
    with closing(read_db(path)) as db:
        require(one(db, 'PRAGMA user_version')[0] == 30, 'Expected schema 30')
        require(one(db, 'PRAGMA quick_check')[0] == 'ok', 'SQLite quick_check failed')
        require(not db.execute('PRAGMA foreign_key_check').fetchall(), 'Broken foreign keys')
        require(one(db, 'SELECT count(*) FROM books')[0] == 2, 'Expected two immutable versions')
        family = one(db, 'SELECT id,current_book_id FROM book_families')
        require(family['current_book_id'] == current, 'Current source relationship changed')
        versions = [tuple(r) for r in db.execute(
            'SELECT book_id,family_id,revision,parent_book_id FROM book_versions ORDER BY revision')]
        require(versions == [(old, family['id'], 1, None), (current, family['id'], 2, old)],
                'Immutable version identities changed')
        removed = one(db, 'SELECT book_id,sha256,bytes,units,blocks FROM removed_sources')
        require(tuple(removed)[:4] == (old, SOURCE_SHA, SOURCE_BYTES, SOURCE_UNITS),
                'Old-source removal marker identity changed')
        require(removed['blocks'] > 0, 'Old canonical block count was not retained')
        for table in PAYLOAD_TABLES:
            require(one(db, f'SELECT count(*) FROM {table} WHERE book_id=?', (old,))[0] == 0,
                    f'Removed source still has {table} payload')
        old_book = one(db, 'SELECT path,units,blocks FROM books WHERE id=?', (old,))
        require((old_book['units'], old_book['blocks']) == (SOURCE_UNITS, removed['blocks']),
                'Old source metadata lost its identity')
        old_path = (root / old_book['path']).resolve() if portable else within(root, old_book['path'])
        require(old_path.is_relative_to(root) and not old_path.exists(), 'Old original still exists')
        old_fp = one(db, 'SELECT sha256,bytes FROM original_fingerprints WHERE book_id=?', (old,))
        require(tuple(old_fp) == (SOURCE_SHA, SOURCE_BYTES), 'Old original fingerprint changed')
        current_book = one(db, 'SELECT path,units FROM books WHERE id=?', (current,))
        current_path = ((root / current_book['path']).resolve() if portable
                        else within(root, current_book['path']))
        require(current_path.is_relative_to(root) and current_path.is_file(), 'Current original missing')
        current_raw = current_path.read_bytes()
        require(current_raw == current_text.encode('utf-8'), 'Current original changed')
        require(hashlib.sha256(current_raw).hexdigest() == result['currentSourceSha256'],
                'Current source hash differs from evidence')
        require(current_book['units'] == utf16(current_text), 'Current UTF-16 coordinate size changed')
        canonical = ''.join(row[0] for row in db.execute(
            'SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (current,)))
        require(canonical == current_text, 'Current canonical text differs from source')
        current_fp = one(db, 'SELECT sha256,bytes FROM original_fingerprints WHERE book_id=?', (current,))
        require(tuple(current_fp) == (result['currentSourceSha256'], len(current_raw)),
                'Current source fingerprint changed')
        markers = db.execute('SELECT kind,row_id,book_id,payload_bytes,preview_sha256 '
                             'FROM removed_generated ORDER BY row_id').fetchall()
        require([r['row_id'] for r in markers] == expected_ids, 'Wrong generated records removed')
        require(all(r['kind'] == 'explanation' and r['book_id'] == old
                    and len(r['preview_sha256']) == 64 for r in markers), 'Bad generated markers')
        ai = db.execute('SELECT id,book_id,start,end,source,content,status FROM ai_explanations ORDER BY id')
        count, remaining_bytes, remaining_complete = 0, 0, 0
        for row in ai:
            count += 1
            require(row['book_id'] == old and row['start'] == 0 and row['end'] == 8
                    and utf16(row['source']) == 8, 'Generated source identity changed')
            require(row['source'] == source_excerpt, 'Generated source quote changed')
            if row['id'] in expected_ids:
                require(row['content'] == '' and row['status'] not in ('complete', 'running', 'queued'),
                        'Removed generated body reappeared')
            else:
                prefix = f'SYNTHETIC-RESULT-{row["id"]}\n'
                require(memory and row['content'] == prefix + 'x' * (64000 - len(prefix))
                        and row['status'] == 'complete', 'Unselected generated body changed')
                remaining_complete += 1
                remaining_bytes += len(row['content'].encode('utf-8'))
        require(count == (1000 if memory else 1), 'Generated identities were deleted or added')
        if memory:
            require((remaining_complete, remaining_bytes) == (920, 58880000), 'Residual AI payload mismatch')
            require(sum(r['payload_bytes'] for r in markers) == 8556000, 'Removed logical byte mismatch')
            require([r['payload_bytes'] for r in markers] == [64000] * 79 + [3500000],
                    'Selected payload byte identities changed')
        else:
            expected_body = '**离线原生旧解释**：这是保存的合成生成正文。（预览后修改）'
            require(markers[0]['payload_bytes'] == len(expected_body.encode('utf-8')),
                    'Native removed payload size mismatch')
        # Retained source excerpts remain tied to the old immutable identity.
        quotes = db.execute('SELECT book_id,start,end,body FROM quotes').fetchall()
        require([tuple(r) for r in quotes] == [(old, 0, 8, source_excerpt)], 'Personal quote changed')
        notes = db.execute('SELECT id,book_id,body,explanation_id,excerpt FROM ideas ORDER BY id').fetchall()
        if memory:
            require(len(notes) == 20, 'Personal notes lost')
            for identity, row in enumerate(notes, 1):
                origin = 1001 - identity
                require(tuple(row) == (identity, old, f'合成个人点子 {identity} 保留', origin,
                                       f'SYNTHETIC-RESULT-{origin}'), 'Personal note or saved AI excerpt changed')
            require([tuple(r) for r in db.execute('SELECT name,body FROM idea_drafts')] ==
                    [('new:1:0', '保留的合成点子草稿')], 'Personal draft changed')
            require([tuple(r) for r in db.execute('SELECT topic_id,body FROM ai_drafts')] ==
                    [(1000, '保留的合成追问草稿')], 'AI question draft changed')
        else:
            require(len(notes) == 2, 'Native personal notes lost')
            require(tuple(notes[0]) == (result['noteId'], old, '自己的旧版想法完整保留',
                                       result['explanationId'], '保存的合成生成正文'),
                    'Native saved note/excerpt changed')
            require(notes[1]['book_id'] == old and notes[1]['body'] == '预览之后新保存的个人点子',
                    'Stale-preview personal note lost')
        usage = one(db, 'SELECT book_id,task,reported_total,reported_input,reported_output,state FROM ai_usage_attempts')
        require(tuple(usage) == (old, 'explain', 37, 21, 16, 'complete'), 'Historical token accounting changed')
        preserved = {name: table_digest(db, name) for name in
                     ['removed_generated', 'removed_sources', 'book_versions', 'book_families',
                      'ai_explanations', 'ideas', 'idea_revisions', 'idea_drafts', 'ai_drafts',
                      'quotes', 'read_ranges', 'ai_usage_attempts', 'original_fingerprints']}
        return {'tables': preserved, 'currentOriginalSha256': digest(current_path),
                'currentCanonicalSha256': hashlib.sha256(canonical.encode('utf-8')).hexdigest(),
                'removedGenerated': len(markers), 'remainingCompleteResults': remaining_complete,
                'remainingGeneratedPayloadBytes': remaining_bytes,
                'removedLogicalPayloadBytes': sum(r['payload_bytes'] for r in markers)}


def header(stream):
    raw = stream.read(4)
    require(len(raw) == 4, 'Truncated backup header')
    size, = struct.unpack('<I', raw)
    require(2 <= size <= 8192, 'Oversized backup header')
    raw = stream.read(size)
    require(len(raw) == size, 'Truncated backup JSON')
    return json.loads(raw.decode('utf-8'))


def check_archive(path, root, result, memory, source_excerpt, expected):
    entries = {}
    with path.open('rb') as stream, tempfile.TemporaryDirectory(prefix='bandu-cleanup-audit-') as tmp:
        require(stream.read(8) == b'BANDU01\n', 'Wrong backup format')
        meta = header(stream)
        require(meta['version'] == 1 and meta['schema'] == 30 and meta['books'] == 2
                and meta['logicalBooks'] == 1 and meta['secrets'] is False,
                'Backup metadata/credential policy mismatch')
        current = result['currentBookId']
        permitted = {'reader.sqlite', f'originals/{current}.txt'}
        temp = Path(tmp)
        while True:
            entry = header(stream)
            if 'end' in entry:
                require(entry['end'] == len(entries) == 2 and not stream.read(1),
                        'Backup terminator/count/trailing bytes mismatch')
                break
            name, length = entry['name'], entry['length']
            require(name in permitted and name not in entries and 0 < length < 1024 ** 3,
                    'Unexpected backup member, credentials or old original')
            target = temp.joinpath(*name.split('/'))
            target.parent.mkdir(exist_ok=True)
            state, remaining = hashlib.sha256(), length
            with target.open('wb') as output:
                while remaining:
                    chunk = stream.read(min(65536, remaining))
                    require(chunk, 'Truncated backup payload')
                    state.update(chunk)
                    output.write(chunk)
                    remaining -= len(chunk)
            require(state.hexdigest() == entry['sha256'], 'Backup member hash mismatch')
            entries[name] = {'bytes': length, 'sha256': state.hexdigest()}
        require(set(entries) == permitted, 'Missing backup database/current original')
        archived = check_database(temp / 'reader.sqlite', temp, result, memory, source_excerpt, portable=True)
        require(archived == expected, 'Archive snapshot lost retained identities or payload')
    return {'sha256': digest(path), 'bytes': path.stat().st_size, 'entries': entries,
            'credentialsExcluded': True}


def check_memory(root, result):
    marker, report, summary = load(root / 'memory-probe-input.json'), load(root / 'report.json'), load(root / 'process-summary.json')
    require(marker['synthetic'] and marker['contentCleanupOnly'] and marker['realRequests'] == 0
            and marker['payloadConstructionBeforeAppLaunch'] and marker['schema'] == 12,
            'Wrong synthetic memory preparation')
    require(marker['generatedRecords'] == 1000 and marker['generatedPayloadBytes'] == 67436000
            and marker['largestGeneratedBytes'] == 3500000 and marker['cycles'] == 4,
            'Wrong initial generated payload workload')
    require(result['generatedRecordsBefore'] == 1000 and result['remainingCompleteResults'] == 920
            and result['remainingGeneratedPayloadBytes'] == 58880000
            and result['clearedLogicalBytesByCycle'] == [4716000, 5996000, 7276000, 8556000]
            and sorted(result['clearedResultIds']) == list(range(921, 1001)),
            'Cleanup workload result metadata mismatch')
    require(1 <= result['maximumMountedMetadataRows'] <= 20
            and result['personalRecordsDigestBefore'] == result['personalRecordsDigestAfter'],
            'Metadata paging/personal record digest mismatch')
    require(report['contentCleanupVerified'] and report['attemptedRequests'] == 0
            and report['libraryClosedBeforeReport'] and not report['screenshotsCaptured'],
            'Wrong diagnostic entry, requests or screenshot mode')
    phases = report['phases']
    expected = ['cleanup-migrated-metadata-start', 'cleanup-shelf-1000-existing-results', 'cleanup-large-reader-open']
    for cycle in range(4):
        expected.extend(f'{name}-{cycle}' for name in ['cleanup-metadata-page', 'cleanup-reference-preview',
                        'cleanup-preview-cancelled', 'cleanup-committed-and-history-retained'])
    expected.extend(['cleanup-large-reader-closed', 'cleanup-small-current-reader-open',
                     'cleanup-old-source-preview-20m', 'cleanup-old-source-cancelled',
                     'cleanup-old-source-committed', 'cleanup-full-backup-created',
                     'cleanup-backup-inspected-not-activated'])
    require([phase['name'] for phase in phases] == expected, 'Missing or reordered cleanup phases')
    require(all(a['ms'] < b['ms'] and a['utcMs'] < b['utcMs'] for a, b in zip(phases, phases[1:])),
            'Nonmonotonic diagnostic phases')
    with (root / 'process-memory.csv').open(encoding='utf-8-sig', newline='') as stream:
        samples = [{key: int(value) for key, value in row.items()} for row in csv.DictReader(stream)]
    require(len(samples) == summary['samples'] and len(samples) >= 100, 'Insufficient OS samples')
    require(all(a['ms'] < b['ms'] and a['utcMs'] <= b['utcMs'] for a, b in zip(samples, samples[1:])),
            'Nonmonotonic OS samples')
    require(samples[0]['utcMs'] <= phases[0]['utcMs'] and samples[-1]['utcMs'] >= phases[-1]['utcMs'],
            'OS samples do not span application phases')
    require(all(s['workingSetBytes'] > 0 and s['privateCommitBytes'] > 0
                and s['osPeakWorkingSetBytes'] >= s['workingSetBytes']
                and s['osPeakPrivateCommitBytes'] >= s['privateCommitBytes']
                and s['observedChildren'] == 0 for s in samples), 'Invalid OS counters or child processes')
    values = {}
    for source, field in [('workingSetBytes', 'peakWorkingSetMiB'), ('privateCommitBytes', 'peakPrivateCommitMiB'),
                          ('osPeakWorkingSetBytes', 'osPeakWorkingSetMiB'), ('osPeakPrivateCommitBytes', 'osPeakPrivateCommitMiB')]:
        values[field] = max(s[source] for s in samples) / 1048576
        require(abs(values[field] - summary[field]) < 0.00001, f'OS summary mismatch: {field}')
    require(summary['observedChildren'] == 0 and summary['childCheckIntervalMs'] == 2000,
            'Child process observation contract changed')
    values.update(samples=len(samples), phases=len(phases),
                  durationMs=samples[-1]['ms'], sampledEveryApproximatelyMs=200,
                  privateCommitSoftTargetMiB=250,
                  privateCommitSoftTargetMet=values['osPeakPrivateCommitMiB'] <= 250)
    return values


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    root = args.root.resolve()
    require(root.drive.upper() == 'D:', 'Only an owned D: diagnostic root is accepted')
    memory = (root / 'content-cleanup-probe.json').is_file()
    require((root.parent == Path('D:/codex-toolchains/benchmarks').resolve()
             and root.name.startswith('bandu-full-v056-cleanup-')) if memory else
            (root.parent.name == 'integration' and root.parent.parent.name == 'artifacts'
             and root.name.startswith('content-cleanup-v056-')), 'Wrong diagnostic root')
    require(not args.output.exists(), 'Use a new audit output; preserve earlier evidence')
    require(not (root / 'error.txt').exists(), 'Application recorded an error')
    result = load(root / ('content-cleanup-probe.json' if memory else 'result.json'))
    require(result['schema'] == 30 and result['realApiRequests'] == 0 and not result['backupActivated'],
            'Wrong schema, unexpected API request or activated restore')
    require(result['historicalUsageAttempts'] == 1 and result['historicalReportedTokens'] == 37,
            'Wrong retained historical usage metadata')
    require(result['newSyntheticStreamRequests'] == 0 if memory else
            result['version'] == '0.56.0' and result['syntheticOnly'] and result['offlineRequests'] == 0,
            'Unexpected new request or version')
    require(SEED_SOURCE.is_file() and SEED_SOURCE.stat().st_size == SOURCE_BYTES
            and digest(SEED_SOURCE) == SOURCE_SHA, 'Trusted synthetic source identity changed')
    with SEED_SOURCE.open(encoding='utf-8') as seed:
        source_excerpt = seed.read(16).encode('utf-16-le')[:16].decode('utf-16-le')
    source = check_database(root / 'reader.sqlite', root, result, memory, source_excerpt)
    restored = within(root, result['inspectedDirectory'])
    require(restored.parent == root / 'restored-libraries' and (restored / 'validated.json').is_file()
            and not (restored / 'secrets').exists() and not (restored / 'credentials.bin').exists(),
            'Invalid inspected restore or credentials present')
    require(check_database(restored / 'reader.sqlite', root, result, memory, source_excerpt) == source,
            'Inspected database lost retained records')
    require(not (root / 'library-activations').exists(), 'Inspection activated a library')
    backup = within(root, result['backup'])
    require(backup.parent == root / 'backup-export' and backup.stat().st_size == result['backupBytes'],
            'Backup path or size mismatch')
    archive = check_archive(backup, root, result, memory, source_excerpt, source)
    if not memory:
        require(archive['sha256'] == result['backupSha256'], 'Native backup digest mismatch')
    images = {}
    if not memory:
        from PIL import Image
        require(set(result['screenshots']) == set(SCREENSHOTS), 'Incomplete native screenshots')
        for name in SCREENSHOTS:
            path = within(root, result['screenshots'][name])
            require(path == root / (name + '.png'), 'Unexpected screenshot path')
            with Image.open(path) as image:
                image.load()
                require(image.format == 'PNG' and image.width >= 600 and image.height >= 400,
                        'Invalid or too-small native screenshot')
                images[path.name] = {'sha256': digest(path), 'width': image.width, 'height': image.height}
    audit = {'verified': True, 'kind': 'memory' if memory else 'native', 'root': str(root),
             'schema': 30, 'oldSourceSha256': SOURCE_SHA, 'oldSourceBytesBefore': SOURCE_BYTES,
             'oldSourceUnitsBefore': SOURCE_UNITS, 'currentCanonicalAndOriginalPreserved': True,
             'oldImmutableReferencesAndPersonalRecordsPreserved': True,
             'historicalUsageAttempts': 1, 'historicalReportedTokens': 37,
             'realApiRequests': 0, 'newSyntheticRequests': 0,
             'databaseAudit': source, 'backup': archive, 'inspectedRestoreNotActivated': True,
             'screenshots': images, 'visualReviewRequired': not memory,
             'limits': ('Single Windows Release synthetic workload with hidden window and callback navigation; '
                        'not foreground FPS, physical gestures, GPU, Android PSS or long-duration testing.'
                        if memory else 'Windows Profile native interaction with software rendering; '
                        'not physical Android, Release memory, GPU or long-duration testing.')}
    if memory:
        audit['osMemory'] = check_memory(root, result)
    args.output.write_text(json.dumps(audit, ensure_ascii=False, indent=2), encoding='utf-8')
    print(json.dumps(audit, ensure_ascii=False))


if __name__ == '__main__':
    main()
