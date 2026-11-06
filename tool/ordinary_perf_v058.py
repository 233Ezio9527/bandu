"""Prepare/launch/audit an owned synthetic ordinary Windows release workload.

This tool never sends UI input, captures pixels, invokes an API, reads a user
library, changes caches, or forces GC. Real native input and visual review are
separate operator work. DWM completion samples are conservative upper bounds.
"""
from __future__ import annotations

import argparse
from contextlib import closing
import ctypes
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import statistics
import subprocess
import time


OWNER = Path('D:/codex-toolchains/benchmarks')
SEED = Path('D:/codex-toolchains/fixtures/bandu-navigation-v016-a2b5f954')
SEED_DB_SHA = '90817572fd766802d722793459e03cc7858abc208abd7059fe874b3c8d112102'
SEED_SOURCE_SHA = '68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb'
SEED_REPORT_SHA = '052d4703129b586fad16138cfcf286898d4f2752c9ed1c80cdbb6abba74c4fa8'
RUN_ID = re.compile(r'[a-z0-9][a-z0-9_-]{0,63}')
SHA256 = re.compile(r'[0-9a-f]{64}')
ORDINARY_EXE = re.compile(
    r'D:/codex-toolchains/(?:builds|authoring)/bandu-build-v058[^/]*/'
    r'(?:build/windows/x64/runner/Release|dist/bandu-prototype-0\.58\.0-windows-x64)/bandu_reader\.exe',
    re.IGNORECASE)
OWNED_058 = re.compile(r'D:/codex-toolchains/(?:builds|authoring)/bandu-build-v058[^/]*(?:/.*)?', re.IGNORECASE)
MEMORY_FIELDS = ('workingSetBytes', 'privateCommitBytes', 'osPeakWorkingSetBytes', 'osPeakPrivateCommitBytes')
PAGE_KEYS = {33: 'Page Up', 34: 'Page Down', 35: 'End', 36: 'Home',
             37: 'Arrow Left', 39: 'Arrow Right'}
SCHEMA12_TABLES = {
    'books', 'blocks', 'quotes', 'reading_state', 'chapters', 'epub_runs', 'epub_format',
    'api_profiles', 'companion_settings', 'ai_explanations', 'ai_drafts', 'read_ranges',
    'reading_extent', 'recall_chunks', 'recall_fts', 'recall_fts_data', 'recall_fts_idx',
    'recall_fts_docsize', 'recall_fts_config', 'recall_state', 'ideas', 'idea_tags',
    'idea_runs', 'idea_drafts', 'book_library', 'shelf_groups', 'shelf_tags',
    'reading_options', 'companion_templates', 'file_cleanup', 'reading_marks',
    'rule_templates', 'chapter_undo', 'chapter_undo_meta', 'reading_visits',
}


def require(value: bool, message: str) -> None:
    if not value:
        raise ValueError(message)


def digest(path: Path) -> str:
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def canonical(path: Path) -> Path:
    absolute = Path(os.path.abspath(path))
    resolved = absolute.resolve(strict=True)
    require(os.path.normcase(str(absolute)) == os.path.normcase(str(resolved)),
            f'Alias path refused: {absolute}')
    for item in [absolute, *absolute.parents]:
        require(not item.is_symlink() and not (hasattr(item, 'is_junction') and item.is_junction()),
                f'Linked path refused: {item}')
    return resolved


def owned_root(path: Path, *, fresh: bool = False) -> Path:
    if fresh:
        parent = canonical(path.parent)
        require(not path.exists(), 'A fresh workload is required; no overwrite or cleanup')
        root = parent / path.name
    else:
        root = canonical(path)
    require(root.parent == canonical(OWNER) and re.fullmatch(r'bandu-perf-v058-[A-Za-z0-9_-]+', root.name),
            'Only the owned D:/codex-toolchains/benchmarks/bandu-perf-v058-* tree is accepted')
    return root


def owned_file(root: Path, relative: str) -> Path:
    require(isinstance(relative, str) and relative and ':' not in relative and '\\' not in relative,
            'Portable relative path required')
    part = Path(relative)
    require(not part.is_absolute() and '..' not in part.parts, 'Non-owned relative path')
    result = canonical(root / part)
    require(result.is_relative_to(root) and result.is_file(), 'Evidence outside owned root')
    return result


def json_read(path: Path) -> dict:
    require(path.stat().st_size <= 4 * 1024 * 1024, 'Evidence JSON too large')
    value = json.loads(path.read_text(encoding='utf-8-sig'),
                       parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
    require(isinstance(value, dict), 'Evidence must be an object')
    return value


def json_write(path: Path, value: dict, *, fresh: bool = True) -> None:
    with path.open('x' if fresh else 'w', encoding='utf-8', newline='\n') as stream:
        json.dump(value, stream, ensure_ascii=False, indent=2, allow_nan=False)
        stream.write('\n')


def ordinary_exe(path: Path) -> Path:
    result = canonical(path)
    require(result.is_file() and ORDINARY_EXE.fullmatch(result.as_posix()) is not None,
            'Only an owned058 ordinary Windows Release/dist executable is accepted')
    return result


def bundle_manifest_path(path: Path, bundle: Path, *, fresh: bool = False) -> Path:
    if fresh:
        require(not path.exists(), 'Bundle manifest already exists; no overwrite')
        result = canonical(path.parent) / path.name
    else:
        result = canonical(path)
        require(result.is_file(), 'Expected bundle manifest is not a regular file')
    require(OWNED_058.fullmatch(result.as_posix()) is not None and result.suffix.lower() == '.json'
            and not result.is_relative_to(bundle), 'Bundle manifest must be in an owned058 tree outside the release bundle')
    return result


def bundle_files(bundle: Path) -> list[dict]:
    files = []
    # Inspect directories too: rglob does not necessarily traverse directory
    # links, but a linked directory must still invalidate the complete bundle.
    for item in bundle.rglob('*'):
        resolved = canonical(item)
        require(resolved.is_relative_to(bundle), 'Release bundle escaped its owned directory')
        if resolved.is_dir():
            continue
        require(resolved.is_file(), 'Release bundle has a nonregular entry')
        files.append({'path': resolved.relative_to(bundle).as_posix(),
                      'bytes': resolved.stat().st_size, 'sha256': digest(resolved)})
        require(len(files) <= 10000, 'Release bundle file count exceeds its bound')
    files.sort(key=lambda row: row['path'].casefold())
    require(len({row['path'].casefold() for row in files}) == len(files), 'Duplicate case-insensitive release path')
    require({'bandu_reader.exe', 'data/app.so', 'flutter_windows.dll'} <= {row['path'] for row in files},
            'Ordinary release requires the runner, Dart AOT data/app.so and flutter_windows.dll')
    return files


def bundle_identity(files: list[dict]) -> str:
    return hashlib.sha256(json.dumps(files, sort_keys=True, ensure_ascii=False,
                                     separators=(',', ':'), allow_nan=False).encode('utf-8')).hexdigest()


def validate_bundle_manifest(value: dict) -> None:
    require(value.get('format') == 'ordinary-perf-release-bundle-v058' and value.get('ordinaryRelease') is True,
            'Expected a sealed ordinary058 release bundle manifest')
    files = value.get('files')
    require(isinstance(files, list) and 3 <= len(files) <= 10000, 'Invalid bounded release manifest files')
    for row in files:
        require(isinstance(row, dict) and set(row) == {'path', 'bytes', 'sha256'}, 'Invalid release manifest row')
        name = row['path']
        require(isinstance(name, str) and name and ':' not in name and '\\' not in name
                and not Path(name).is_absolute() and all(part not in ('', '.', '..') for part in name.split('/')),
                'Invalid portable release manifest path')
        require(type(row['bytes']) is int and row['bytes'] >= 0 and isinstance(row['sha256'], str)
                and SHA256.fullmatch(row['sha256']) is not None, 'Invalid release manifest size/hash')
    require(files == sorted(files, key=lambda row: row['path'].casefold())
            and len({row['path'].casefold() for row in files}) == len(files), 'Unsorted/duplicate release manifest paths')
    require({'bandu_reader.exe', 'data/app.so', 'flutter_windows.dll'} <= {row['path'] for row in files}
            and value.get('filesSha256') == bundle_identity(files), 'Incomplete or inconsistent release identity')


def verify_release_bundle(exe: Path, manifest: Path) -> dict:
    exe = ordinary_exe(exe)
    manifest = bundle_manifest_path(manifest, exe.parent)
    value = json_read(manifest)
    validate_bundle_manifest(value)
    require(isinstance(value.get('bundleRoot'), str) and canonical(Path(value['bundleRoot'])) == exe.parent,
            'Expected manifest belongs to a different release directory')
    require(bundle_files(exe.parent) == value['files'], 'Release bundle changed: extra/missing files, size or SHA differ')
    return {'manifest': str(manifest), 'manifestSha256': digest(manifest),
            'filesSha256': value['filesSha256'], 'files': value['files']}


def seal_bundle(args) -> None:
    exe = ordinary_exe(args.exe)
    require(SHA256.fullmatch(args.expected_exe_sha256) is not None
            and digest(exe) == args.expected_exe_sha256, 'Runner differs from the externally preserved normal release SHA')
    output = bundle_manifest_path(args.output, exe.parent, fresh=True)
    files = bundle_files(exe.parent)
    value = {'format': 'ordinary-perf-release-bundle-v058', 'ordinaryRelease': True,
             'createdUtc': utc(), 'bundleRoot': str(exe.parent), 'files': files,
             'filesSha256': bundle_identity(files)}
    json_write(output, value)
    print(json.dumps({'sealedBundle': True, 'manifest': str(output), 'manifestSha256': digest(output),
                      'filesSha256': value['filesSha256'], 'files': len(files)}))


def utc() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def units(text: str) -> int:
    return len(text.encode('utf-16-le')) // 2


def prefix(text: str, maximum: int) -> str:
    data = text.encode('utf-16-le')[:maximum * 2]
    if data and 0xd800 <= int.from_bytes(data[-2:], 'little') <= 0xdbff:
        data = data[:-2]
    return data.decode('utf-16-le')


def marker(root: Path) -> dict:
    value = json_read(owned_file(root, 'ordinary-perf-input.json'))
    require(value.get('synthetic') is True and value.get('ordinaryPerf') is True
            and value.get('realRequests') == 0 and value.get('books') == 1000
            and value.get('sourceUnits') == 3000000 and value.get('mainBookId') == 1,
            'Expected the prepared synthetic 3M/1000 workload')
    require(digest(owned_file(root, 'originals/perf-source.txt')) == value.get('sourceSha256'),
            'Synthetic main source changed')
    for item in value['originalFiles']:
        path = owned_file(root, item['path'])
        require(path.stat().st_size == item['bytes'] and digest(path) == item['sha256'],
                f'Synthetic original changed: {item["path"]}')
    return value


def db_check(connection: sqlite3.Connection) -> None:
    require(connection.execute('PRAGMA integrity_check').fetchone()[0] == 'ok', 'SQLite integrity failure')
    require(not connection.execute('PRAGMA foreign_key_check').fetchall(), 'Foreign-key violation')


def prepare(args) -> None:
    root = owned_root(args.root, fresh=True)
    seed = canonical(SEED)
    seed_db, seed_source, seed_report = seed / 'reader.sqlite', seed / 'originals/navigation-20m.txt', seed / 'report.json'
    require(all(canonical(file).is_relative_to(seed) for file in [seed_db, seed_source, seed_report]), 'Invalid fixed seed paths')
    require(digest(seed_db) == SEED_DB_SHA and digest(seed_source) == SEED_SOURCE_SHA
            and digest(seed_report) == SEED_REPORT_SHA, 'Fixed navigation fixture hashes differ')
    require(not (seed / 'reader.sqlite-wal').exists() or (seed / 'reader.sqlite-wal').stat().st_size == 0,
            'Fixed fixture has a nonempty WAL')
    report = json_read(seed_report)
    require(report.get('verified') is True and report.get('units') == 20000000
            and report.get('schema') == 12 and report.get('realRequests') == 0, 'Unexpected fixture provenance')
    root.mkdir()
    (root / 'originals').mkdir()
    original_files = []
    with closing(sqlite3.connect(seed_db.as_uri() + '?mode=ro&immutable=1', uri=True)) as old, \
            closing(sqlite3.connect(root / 'reader.sqlite')) as connection:
        require(old.execute('PRAGMA user_version').fetchone()[0] == 12
                and old.execute('SELECT id,units FROM books').fetchall() == [(1, 20000000)], 'Not the fixed schema12 fixture')
        old.backup(connection)
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        require(tables == SCHEMA12_TABLES, 'Legacy fixture schema differs; refuse adaptive table deletion')
        connection.execute('PRAGMA foreign_keys=OFF')
        connection.execute("INSERT INTO recall_fts(recall_fts) VALUES('delete-all')")
        for table in sorted(tables - {'recall_fts', 'recall_fts_data', 'recall_fts_idx', 'recall_fts_docsize', 'recall_fts_config'}):
            connection.execute('DELETE FROM ' + table)
        original = root / 'originals/perf-source.txt'
        total, count = 0, 0
        connection.execute('INSERT INTO books VALUES(1,?,?,0,0,?,?)', ('普通性能验证 · 三百万字符', str(original), 'ready', 'text'))
        with original.open('x', encoding='utf-8', newline='') as stream:
            for ordinal, start, body in old.execute('SELECT ordinal,start,body FROM blocks WHERE book_id=1 ORDER BY ordinal'):
                require(ordinal == count and start == total, 'Broken fixed seed coordinates')
                bounded = prefix(body, 3000000 - total)
                if not bounded:
                    break
                connection.execute('INSERT INTO blocks VALUES(1,?,?,?)', (count, total, bounded))
                stream.write(bounded)
                total += units(bounded)
                count += 1
                if total == 3000000:
                    break
        require(total == 3000000, '3M boundary splits an astral character in this fixed seed')
        connection.execute('UPDATE books SET units=?,blocks=? WHERE id=1', (total, count))
        connection.execute('INSERT INTO reading_state VALUES(1,0,22,NULL)')
        connection.execute('INSERT INTO book_library(book_id,sort_key) VALUES(1,0)')
        for identity in range(2, 1001):
            tiny = f'合成唯一书架样本 {identity:04d}，只在本机验证元数据与阅读。\n'
            path = root / f'originals/tiny-{identity:04d}.txt'
            path.write_text(tiny, encoding='utf-8', newline='')
            connection.execute('INSERT INTO books VALUES(?,?,?,?,?,?,?)',
                               (identity, f'唯一书架样本 {identity:04d}', str(path), units(tiny), 1, 'ready', 'text'))
            connection.execute('INSERT INTO blocks VALUES(?,0,0,?)', (identity, tiny))
            connection.execute('INSERT INTO book_library(book_id,sort_key) VALUES(?,?)', (identity, identity))
        connection.commit()
        connection.execute('PRAGMA foreign_keys=ON')
        db_check(connection)
        require(connection.execute('SELECT count(*),count(DISTINCT path) FROM books').fetchone() == (1000, 1000), 'Books are not real unique rows')
        require(connection.execute('SELECT count(DISTINCT body) FROM blocks WHERE book_id>1').fetchone()[0] == 999, 'Tiny book bodies not unique')
        require(connection.execute('SELECT count(*) FROM chapters').fetchone()[0] == 0, 'Derived chapter rows survived')
        connection.execute('VACUUM')
    require(digest(seed_db) == SEED_DB_SHA, 'Read-only seed database changed')
    for path in sorted((root / 'originals').iterdir()):
        original_files.append({'path': path.relative_to(root).as_posix(), 'bytes': path.stat().st_size, 'sha256': digest(path)})
    value = {'format': 'ordinary-perf-input-v058', 'synthetic': True, 'ordinaryPerf': True,
             'createdUtc': utc(), 'fixture': str(root), 'schema': 12, 'books': 1000, 'mainBookId': 1,
             'sourceUnits': 3000000, 'sourceBytes': original.stat().st_size, 'sourceSha256': digest(original),
             'realRequests': 0, 'seedDatabaseSha256': SEED_DB_SHA, 'seedSourceSha256': SEED_SOURCE_SHA,
             'preparedDatabaseSha256': digest(root / 'reader.sqlite'), 'originalFiles': original_files,
             'canonicalConstruction': 'First3M UTF16 units of fixed synthetic seed blocks; all derived records cleared',
             'constructionBeforeMeasuredProcess': True, 'tinyBooksUnique': 999,
             'cacheDisclosure': 'Preparation hashes/constructs input and warms OS file cache; no OS cache eviction performed'}
    json_write(root / 'ordinary-perf-input.json', value)
    print(json.dumps({'prepared': True, 'root': str(root), 'books': 1000, 'sourceUnits': total,
                      'preparedDatabaseSha256': value['preparedDatabaseSha256']}))


def seal_setup(args) -> None:
    root = owned_root(args.root)
    marker(root)
    require(not (root / 'ordinary-perf-seal.json').exists(), 'Setup is already sealed')
    launches = [json_read(path) for path in root.glob('ordinary-perf-launch-*.json')]
    require(any(item.get('phase') == 'setup' and item.get('status') == 'exited' and item.get('exitCode') == 0 for item in launches),
            'A normal executable setup process must first open/migrate/close the fixture')
    require(all(item.get('status') == 'exited' for item in launches), 'A launch remains active or incomplete')
    setup_bundles = []
    for launch in launches:
        bundle = verify_release_bundle(Path(launch['exe']), Path(launch['releaseBundle']['manifest']))
        require(bundle == launch['releaseBundle'] and launch.get('bundleVerifiedAfterExit') is True,
                'Setup release bundle differs or lacks a verified normal exit')
        setup_bundles.append((bundle['manifestSha256'], bundle['filesSha256']))
    require(len(set(setup_bundles)) == 1, 'Setup launches used different complete release bundles')
    database = owned_file(root, 'reader.sqlite')
    before = digest(database)
    with closing(sqlite3.connect(database)) as connection:
        db_check(connection)
        require(connection.execute('PRAGMA user_version').fetchone()[0] == 32, 'Ordinary app has not completed058 migration')
        require(connection.execute('SELECT count(*) FROM books').fetchone()[0] == 1000, 'Book count changed')
        require(connection.execute('SELECT units,state FROM books WHERE id=1').fetchone() == (3000000, 'ready'), 'Main book differs')
        chapters = connection.execute('SELECT count(*),min(start),max(end) FROM chapters WHERE book_id=1').fetchone()
        require(chapters[0] > 0 and chapters[1:] == (0, 3000000), 'Main book was not opened to complete its chapter directory')
        for table in ['api_profiles', 'ai_explanations', 'analysis_jobs', 'ai_usage_attempts']:
            require(connection.execute('SELECT count(*) FROM ' + table).fetchone()[0] == 0, 'Unexpected AI/profile data during setup')
        for (identity,) in connection.execute('SELECT id FROM books ORDER BY id').fetchall():
            row = connection.execute('SELECT config FROM reading_options WHERE book_id=?', (identity,)).fetchone()
            config = json.loads(row[0]) if row else {}
            experience = config.setdefault('experience', {})
            experience.update({'autoEnabled': False, 'readingMode': 'paged'})
            connection.execute('INSERT OR REPLACE INTO reading_options VALUES(?,?)',
                               (identity, json.dumps(config, ensure_ascii=False, separators=(',', ':'))))
            connection.execute('INSERT INTO analysis_settings(book_id,mode) VALUES(?,?) '
                               'ON CONFLICT(book_id) DO UPDATE SET mode=excluded.mode', (identity, 'none'))
        connection.commit()
        db_check(connection)
        connection.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        with closing(sqlite3.connect(root / 'ordinary-perf-setup.sqlite')) as snapshot:
            connection.backup(snapshot)
    value = {'format': 'ordinary-perf-seal-v058', 'syntheticOnly': True, 'createdUtc': utc(),
             'beforeDatabaseSha256': before, 'sealedDatabaseSha256': digest(database),
             'snapshotSha256': digest(root / 'ordinary-perf-setup.sqlite'), 'schema': 32,
             'books': 1000, 'mainBookChapters': chapters[0], 'autoEnabled': False,
             'readingMode': 'paged', 'analysisMode': 'none', 'realRequests': 0,
             'releaseBundleManifestSha256': setup_bundles[0][0],
             'releaseBundleFilesSha256': setup_bundles[0][1],
             'setupLaunchHashes': [{'runId': item['runId'], 'exeSha256': item['exeSha256'],
                                    'releaseBundleFilesSha256': item['releaseBundle']['filesSha256']}
                                   for item in launches]}
    json_write(root / 'ordinary-perf-seal.json', value)
    print(json.dumps({'sealed': True, 'root': str(root), 'databaseSha256': value['sealedDatabaseSha256']}))


class WindowsProcess:
    """Read this explicitly launched process; do not attach to other apps."""
    def __init__(self, pid: int):
        require(os.name == 'nt', 'Native launch requires Windows')
        from ctypes import wintypes
        self.kernel = ctypes.WinDLL('kernel32', use_last_error=True)
        self.psapi = ctypes.WinDLL('psapi', use_last_error=True)
        self.kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
        self.kernel.OpenProcess.restype = wintypes.HANDLE
        self.kernel.CloseHandle.argtypes = [wintypes.HANDLE]
        self.kernel.GetProcessTimes.argtypes = [wintypes.HANDLE, *([ctypes.POINTER(wintypes.FILETIME)] * 4)]
        self.kernel.QueryPerformanceCounter.argtypes = [ctypes.POINTER(ctypes.c_longlong)]
        self.kernel.QueryPerformanceFrequency.argtypes = [ctypes.POINTER(ctypes.c_longlong)]
        self.kernel.GetSystemTimePreciseAsFileTime.argtypes = [ctypes.POINTER(wintypes.FILETIME)]
        class Counters(ctypes.Structure):
            _fields_ = [('cb', wintypes.DWORD), ('PageFaultCount', wintypes.DWORD)] + [
                (name, ctypes.c_size_t) for name in ['PeakWorkingSetSize', 'WorkingSetSize',
                'QuotaPeakPagedPoolUsage', 'QuotaPagedPoolUsage', 'QuotaPeakNonPagedPoolUsage',
                'QuotaNonPagedPoolUsage', 'PagefileUsage', 'PeakPagefileUsage', 'PrivateUsage']]
        self.Counters = Counters
        self.psapi.GetProcessMemoryInfo.argtypes = [wintypes.HANDLE, ctypes.POINTER(Counters), wintypes.DWORD]
        self.handle = self.kernel.OpenProcess(0x410, False, pid)
        require(bool(self.handle), 'Cannot query the launched process')
        created, exited, kernel, user = (wintypes.FILETIME() for _ in range(4))
        require(bool(self.kernel.GetProcessTimes(self.handle, ctypes.byref(created), ctypes.byref(exited),
                                                ctypes.byref(kernel), ctypes.byref(user))), 'Process creation clock unavailable')
        self.created_micros = self.filetime_micros(created)

    @staticmethod
    def filetime_micros(value) -> int:
        return ((value.dwHighDateTime << 32) | value.dwLowDateTime) // 10 - 11644473600000000

    @staticmethod
    def clock() -> dict:
        from ctypes import wintypes
        kernel = ctypes.WinDLL('kernel32', use_last_error=True)
        before, frequency, after = ctypes.c_longlong(), ctypes.c_longlong(), ctypes.c_longlong()
        now = wintypes.FILETIME()
        kernel.QueryPerformanceCounter(ctypes.byref(before))
        kernel.GetSystemTimePreciseAsFileTime(ctypes.byref(now))
        kernel.QueryPerformanceCounter(ctypes.byref(after))
        kernel.QueryPerformanceFrequency(ctypes.byref(frequency))
        return {'qpcBefore': before.value, 'qpcAfter': after.value,
                'qpcFrequency': frequency.value, 'utcMicros': WindowsProcess.filetime_micros(now)}

    def memory(self) -> dict:
        value = self.Counters()
        value.cb = ctypes.sizeof(value)
        require(bool(self.psapi.GetProcessMemoryInfo(self.handle, ctypes.byref(value), value.cb)), 'Memory counters unavailable')
        return {'workingSetBytes': value.WorkingSetSize, 'privateCommitBytes': value.PrivateUsage,
                'osPeakWorkingSetBytes': value.PeakWorkingSetSize, 'osPeakPrivateCommitBytes': value.PeakPagefileUsage}

    def close(self) -> None:
        self.kernel.CloseHandle(self.handle)


def sample_process_memory(process, native, stream, details: dict, timeout_seconds: int) -> None:
    """Read lifetime counters only after observing exit before the final query."""
    started = time.monotonic()
    details.update({'samples': 0, 'peaks': {}, 'lifetimePeakCaptureComplete': False})

    def sample(*, exited: bool) -> None:
        memory = native.memory()
        require(set(memory) == set(MEMORY_FIELDS)
                and all(type(memory[key]) is int and memory[key] >= 0 for key in MEMORY_FIELDS),
                'Invalid native memory counters')
        for key, number in memory.items():
            details['peaks'][key] = max(details['peaks'].get(key, 0), number)
        stream.write(json.dumps({'sample': details['samples'],
                                 'elapsedMs': (time.monotonic() - started) * 1000,
                                 'phase': 'after-process-exit' if exited else 'periodic',
                                 'processExitCodeBeforeQuery': process.returncode if exited else None,
                                 **memory}) + '\n')
        stream.flush()
        details['samples'] += 1

    while True:
        if process.poll() is not None:
            try:
                sample(exited=True)
            except ValueError as error:
                details['finalMemoryReadErrorAfterProcessExit'] = str(error)
            else:
                details['lifetimePeakCaptureComplete'] = True
                details['finalMemorySample'] = details['samples'] - 1
            details.update({'status': 'exited', 'exitCode': process.returncode, 'finishedUtc': utc()})
            return
        try:
            sample(exited=False)
        except ValueError as error:
            if process.poll() is None:
                details.update({'status': 'memory-observer-error-app-left-running', 'error': str(error)})
                raise
            # Even if a periodic query races process exit, attempt a distinct
            # query with exit already established; never infer full coverage.
            details['periodicMemoryReadErrorDuringExit'] = str(error)
            continue
        if time.monotonic() - started > timeout_seconds:
            details.update({'status': 'timeout-app-left-running', 'finishedUtc': utc()})
            raise TimeoutError('Operator timeout; app left running and all evidence retained')
        time.sleep(.1)


def launch(args) -> None:
    require(os.name == 'nt', 'This launches the ordinary Windows release')
    root = owned_root(args.root)
    value = marker(root)
    require(RUN_ID.fullmatch(args.run_id) is not None, 'Simple unique run ID required')
    require(30 <= args.timeout_seconds <= 3600, 'Operator timeout must be between30 and3600 seconds')
    if args.phase == 'measurement':
        seal = json_read(owned_file(root, 'ordinary-perf-seal.json'))
        require(seal.get('syntheticOnly') is True and seal.get('schema') == 32, 'Seal ordinary setup first')
    exe = ordinary_exe(args.exe)
    require(re.fullmatch(r'[0-9a-f]{64}', args.expected_exe_sha256) is not None
            and digest(exe) == args.expected_exe_sha256, 'Executable differs from the supplied preserved normal release SHA256')
    bundle = verify_release_bundle(exe, args.expected_bundle_manifest)
    if args.phase == 'measurement':
        require(bundle['manifestSha256'] == seal.get('releaseBundleManifestSha256')
                and bundle['filesSha256'] == seal.get('releaseBundleFilesSha256'),
                'Measurement release differs from the setup-sealed complete bundle')
    record = root / f'ordinary-perf-launch-{args.run_id}.json'
    for path in [record, root / f'ordinary-perf-{args.run_id}.jsonl', root / f'ordinary-perf-memory-{args.run_id}.jsonl']:
        require(not path.exists(), 'Run ID already exists; failures are retained')
    mode = getattr(args, 'mode', 'latency')
    require(mode in ('latency', 'cadence', 'boundary'), 'Known observer mode required')
    require(args.phase != 'setup' or mode == 'latency', 'Setup must use the original latency observer')
    command = [str(exe), f'--ordinary-perf-root={root}', f'--ordinary-perf-run={args.run_id}']
    if mode != 'latency':
        command.append(f'--ordinary-perf-mode={mode}')
    stdout = (root / f'ordinary-perf-stdout-{args.run_id}.log').open('xb')
    stderr = (root / f'ordinary-perf-stderr-{args.run_id}.log').open('xb')
    before = WindowsProcess.clock()
    try:
        process = subprocess.Popen(command, cwd=exe.parent, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr)
    finally:
        stdout.close()
        stderr.close()
    after = WindowsProcess.clock()
    native = WindowsProcess(process.pid)
    details = {'format': 'ordinary-perf-launch-v058', 'syntheticOnly': True, 'runId': args.run_id,
               'phase': args.phase, 'mode': mode, 'status': 'running', 'pid': process.pid, 'createdUtc': utc(),
               'exe': str(exe), 'exeSha256': digest(exe), 'expectedNormalReleaseSha256': args.expected_exe_sha256,
               'releaseBundle': bundle, 'bundleVerifiedAfterExit': False,
               'command': command, 'externalBeforeCreateProcess': before, 'externalAfterCreateProcess': after,
               'externalProcessCreationUtcMicros': native.created_micros,
               'launchQpc': before['qpcAfter'],
               'workloadMarkerSha256': digest(root / 'ordinary-perf-input.json'),
               'sourceSha256': value['sourceSha256'], 'cacheState': 'Fresh application process; OS file cache was not flushed',
               'setupSealSha256': digest(root / 'ordinary-perf-seal.json') if args.phase == 'measurement' else None,
               'uiInputOrScreenshotsByThisTool': False, 'observerOverheadAndMemorySamplingIncluded': True,
               'sampleIntervalMs': 100, 'memoryScope': 'Launched process; OS lifetime peaks. No process-tree aggregate claim.'}
    json_write(record, details)
    print(json.dumps({'launched': True, 'pid': process.pid, 'runId': args.run_id, 'root': str(root)}), flush=True)
    try:
        with (root / f'ordinary-perf-memory-{args.run_id}.jsonl').open('x', encoding='utf-8') as stream:
            sample_process_memory(process, native, stream, details, args.timeout_seconds)
        if verify_release_bundle(exe, args.expected_bundle_manifest) != bundle:
            details['status'] = 'release-bundle-changed'
            raise ValueError('Release bundle changed while the ordinary process was running')
        details['bundleVerifiedAfterExit'] = True
    finally:
        try:
            json_write(record, details, fresh=False)
        finally:
            native.close()


def percentile(values: list[float], fraction: float) -> float | None:
    return sorted(values)[max(0, math.ceil(len(values) * fraction) - 1)] if values else None


def distribution(values: list[float]) -> dict:
    return {'samples': len(values), 'medianMs': statistics.median(values) if values else None,
            'p95Ms': percentile(values, .95), 'minimumMs': min(values) if values else None,
            'maximumMs': max(values) if values else None, 'p95Method': 'Nearest rank; small-n P95 may equal maximum'}


def frame_issues(event: dict) -> list[str]:
    issues = []
    for key in ['compositionEnabled', 'foregroundAtArm', 'foregroundAtCompletion',
                'visibleNotMinimized', 'onScreen', 'cloakedKnown', 'windowRectKnown',
                'extraRegularVsyncFrameRequested', 'notPhotonLatency',
                'upperBoundIncludesAdditionalRegularFrameAndDwmWait',
                'upperBoundIncludesReleaseTimingReportBatchDelay', 'rasterFenceMatched']:
        if event.get(key) is not True:
            issues.append(key)
    for key in ['staleInputAtArm', 'supersededAfterArm']:
        if event.get(key) is not False:
            issues.append(key)
    if type(event.get('foregroundAtRequest')) is not bool:
        issues.append('missing foreground-at-request qualification')
    if event.get('cloaked') != 0 or type(event.get('dwmFlushHresult')) is not int or event['dwmFlushHresult'] < 0:
        issues.append('DWM failure or cloak')
    rect = event.get('windowRect')
    if not isinstance(rect, list) or len(rect) != 4 or not all(type(n) is int for n in rect) or rect[2] <= rect[0] or rect[3] <= rect[1]:
        issues.append('invalid window rectangle')
    clocks = [event.get(key) for key in ['armRequestedQpc', 'armQpc', 'nextFrameQpc', 'completedQpc']]
    if not all(type(n) is int and n > 0 for n in clocks) or clocks != sorted(clocks):
        issues.append('invalid monotonic native clocks')
    if type(event.get('qpcFrequency')) is not int or event['qpcFrequency'] <= 0:
        issues.append('invalid QPC frequency')
    target, fenced = event.get('targetFrameNumber'), event.get('rasterFenceFrameNumber')
    if type(target) is not int or target < 0 or type(fenced) is not int or fenced != target:
        issues.append('raster fence does not match exact target frame')
    arrival, evidence = event.get('rasterFenceArrivalUtcMicros'), event.get('evidenceUtcMicros')
    if type(arrival) is not int or type(evidence) is not int or evidence <= 0 or arrival < evidence:
        issues.append('raster fence arrival precedes framework evidence or is missing')
    if type(event.get('rasterFenceWaitMicros')) is not int or event['rasterFenceWaitMicros'] < 0:
        issues.append('invalid raster fence wait disclosure')
    return issues


def json_lines(path: Path) -> list[dict]:
    require(path.stat().st_size <= 16 * 1024 * 1024, 'Observer log too large')
    rows = [json.loads(line, parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
            for line in path.read_text(encoding='utf-8-sig').splitlines() if line.strip()]
    require(rows and all(isinstance(row, dict) for row in rows), 'Invalid observer log')
    return rows


def summarize(args) -> None:
    root = owned_root(args.root)
    value = marker(root)
    seal = json_read(owned_file(root, 'ordinary-perf-seal.json'))
    require(seal.get('schema') == 32 and seal.get('syntheticOnly') is True, 'Setup seal missing')
    require(not args.output.exists() and canonical(args.output.parent) == root, 'New summary output inside workload required')
    runs = args.runs or [path.stem[len('ordinary-perf-launch-'):] for path in sorted(root.glob('ordinary-perf-launch-*.json'))
                        if json_read(path).get('phase') == 'measurement']
    require(runs and len(runs) == len(set(runs)) and all(RUN_ID.fullmatch(run) for run in runs), 'Unique measurement run IDs required')
    operator_review, operator_hash = {}, None
    if args.observations:
        review_file = owned_file(root, args.observations)
        review = json_read(review_file)
        require(review.get('format') == 'ordinary-perf-ui-observations-v058'
                and review.get('syntheticOnly') is True and isinstance(review.get('operator'), str)
                and review['operator'] and isinstance(review.get('runs'), list), 'Invalid external UI observations')
        operator_hash = digest(review_file)
        for observed in review['runs']:
            require(observed.get('runId') not in operator_review and observed.get('runId') in runs,
                    'UI observations refer to an unknown/duplicate run')
            require(isinstance(observed.get('reopenInputSequences', []), list)
                    and all(type(n) is int and n > 0 for n in observed.get('reopenInputSequences', [])),
                    'Explicit native input sequence IDs required for reopen attribution')
            frames = []
            for frame in observed.get('screenshots', []):
                path = owned_file(root, frame['path'])
                require(path.suffix.lower() == '.png' and digest(path) == frame['sha256']
                        and path.open('rb').read(8) == b'\x89PNG\r\n\x1a\n', 'Operator frame hash/format mismatch')
                frames.append({'path': frame['path'], 'sha256': digest(path)})
            require(frames, 'Reopen/operability attribution requires retained operator frames')
            operator_review[observed['runId']] = {**observed, 'screenshots': frames, 'operator': review['operator']}
    summaries, all_startup, all_creation, all_open, all_reopen, all_pages = [], [], [], [], [], []
    exe_hashes, bundle_hashes = set(), set()
    for run in runs:
        launch_file = owned_file(root, f'ordinary-perf-launch-{run}.json')
        launch_record = json_read(launch_file)
        require(launch_record.get('mode', 'latency') == 'latency',
                'Passive cadence/boundary logs require the separate cadence auditor')
        require(launch_record.get('phase') == 'measurement' and launch_record.get('status') == 'exited'
                and launch_record.get('exitCode') == 0, 'Incomplete or nonmeasurement process')
        require(launch_record.get('setupSealSha256') == digest(root / 'ordinary-perf-seal.json')
                and launch_record.get('workloadMarkerSha256') == digest(root / 'ordinary-perf-input.json'), 'Run fixture/seal mismatch')
        exe_hashes.add(launch_record['exeSha256'])
        require(launch_record['exeSha256'] == launch_record['expectedNormalReleaseSha256'], 'Normal executable SHA differs')
        bundle = verify_release_bundle(Path(launch_record['exe']), Path(launch_record['releaseBundle']['manifest']))
        require(bundle == launch_record['releaseBundle'] and launch_record.get('bundleVerifiedAfterExit') is True,
                'Launched release bundle differs or was not verified after exit')
        runner_hash = next(row['sha256'] for row in bundle['files'] if row['path'] == 'bandu_reader.exe')
        require(runner_hash == launch_record['exeSha256'], 'Launch runner SHA differs from complete bundle')
        require(bundle['manifestSha256'] == seal.get('releaseBundleManifestSha256')
                and bundle['filesSha256'] == seal.get('releaseBundleFilesSha256'), 'Run release differs from setup bundle')
        bundle_hashes.add((bundle['manifestSha256'], bundle['filesSha256']))
        log = owned_file(root, f'ordinary-perf-{run}.jsonl')
        rows = json_lines(log)
        require([row.get('sequence') for row in rows] == list(range(1, len(rows) + 1)), 'Observer sequence gap')
        by_sequence = {row['sequence']: row for row in rows}
        clocks = [row for row in rows if row['event'] == 'native-clock-enabled']
        require(len(clocks) == 1 and clocks[0]['pid'] == launch_record['pid']
                and clocks[0]['processCreationUtcMicros'] == launch_record['externalProcessCreationUtcMicros'], 'External/native process identity or creation time mismatch')
        clock = clocks[0]
        before, after = launch_record['externalBeforeCreateProcess'], launch_record['externalAfterCreateProcess']
        require(before['utcMicros'] - 1000 <= clock['processCreationUtcMicros'] <= after['utcMicros'] + 1000,
                'OS process creation outside external launch bracket')
        startup, creation, opens, reopens, pages, excluded, seen = [], [], [], [], [], [], set()
        included = []
        observations = operator_review.get(run, {})
        reopen_inputs = set(observations.get('reopenInputSequences', []))
        first_reader_seen = False
        prior_framework_ranges = None
        prior_framework_sequence = 0
        for event in [row for row in rows if row['event'] == 'native-dwm-complete']:
            issues = frame_issues(event)
            if 'invalid monotonic native clocks' in issues or 'invalid QPC frequency' in issues:
                excluded.append({'sequence': event['sequence'], 'reasons': issues})
                continue
            framework = by_sequence.get(event.get('requestedByEventSequence'), {})
            evidence_utc = event.get('evidenceUtcMicros')
            if type(evidence_utc) is not int or evidence_utc <= 0 or evidence_utc != framework.get('evidenceUtcMicros'):
                issues.append('native evidence timestamp differs from its framework event')
            if event.get('targetFrameNumber') != framework.get('targetFrameNumber'):
                issues.append('raster target differs from requested framework frame')
            if event.get('qpcFrequency') != clock['qpcFrequency'] or clock['qpcFrequency'] != before['qpcFrequency']:
                issues.append('frequency mismatch')
            # QPC/FILETIME agreement catches a changed wall clock used for startup.
            if all(type(event.get(key)) is int for key in ['completedQpc', 'completedUtcMicros']):
                projected = clock['utcMicros'] + (event['completedQpc'] - clock['qpc']) * 1000000 / clock['qpcFrequency']
                if abs(event['completedUtcMicros'] - projected) > 5000:
                    issues.append('UTC/QPC calibration exceeds5ms')
            if event.get('label') == 'shelf-ready':
                if framework.get('event') != 'framework-shelf-controls-ready':
                    issues.append('missing corresponding framework shelf event')
                metric = 'processCreationToShelfDwmUpperBound'
                require(type(event.get('completedUtcMicros')) is int, 'Missing native completion UTC')
                latency = (event['completedQpc'] - launch_record['launchQpc']) * 1000 / clock['qpcFrequency']
                from_creation = (event['completedUtcMicros'] - clock['processCreationUtcMicros']) / 1000
                if latency < 0:
                    issues.append('negative startup')
                if not issues and not startup:
                    startup.append(latency)
                    creation.append(from_creation)
            elif event.get('label') == 'reader-visible':
                for key in ['inputMatchesExpectedAction', 'inputEligibleForReaderLatency']:
                    if event.get(key) is not True:
                        issues.append(key)
                if framework.get('event') != 'framework-reader-visible' or event.get('evidence', {}).get('bookId') != 1:
                    issues.append('missing corresponding main reader event')
                if event.get('evidence', {}).get('ranges') != framework.get('ranges'):
                    issues.append('native evidence differs from requested viewport ranges')
                ranges = framework.get('ranges')
                if (not isinstance(ranges, list) or not ranges or len(ranges) > 16
                    or any(not isinstance(pair, list) or len(pair) != 2
                           or not all(type(n) is int for n in pair) or not 0 <= pair[0] < pair[1] <= 3000000
                           for pair in ranges)):
                    issues.append('invalid bounded canonical viewport ranges')
                elif any(ranges[i][0] < ranges[i - 1][1] for i in range(1, len(ranges))):
                    issues.append('canonical viewport ranges are not ordered/disjoint')
                open_requested = any(
                    row['event'] == 'framework-book-open-request' and row.get('bookId') == 1
                    and prior_framework_sequence < row['sequence'] < framework.get('sequence', 0)
                    for row in rows)
                if ranges == prior_framework_ranges and not open_requested:
                    issues.append('canonical viewport did not change')
                prior_framework_ranges = ranges
                prior_framework_sequence = framework.get('sequence', prior_framework_sequence)
                identity = event.get('inputSequence')
                if type(identity) is not int or identity <= 0 or identity in seen:
                    issues.append('missing or duplicate actual native input')
                if not (type(event.get('inputQpc')) is int and 0 < event['inputQpc'] <= event['armRequestedQpc']):
                    issues.append('invalid input QPC')
                if event.get('inputUtcMicros', 0) > framework.get('evidenceUtcMicros', 0):
                    issues.append('queued measurement sampled a newer input than its viewport event')
                if event.get('expectedInputMessage') != event.get('inputMessage') or (
                    event.get('expectedVirtualKey') != 0 and event.get('expectedVirtualKey') != event.get('inputVirtualKey')
                ):
                    issues.append('native input differs from expected action fields')
                latency = (event['completedQpc'] - event.get('inputQpc', event['completedQpc'])) * 1000 / event['qpcFrequency']
                action = by_sequence.get(framework.get('latestNativeActionSequence'), {})
                if event.get('inputMessage') == 0x100 and event.get('inputVirtualKey') in PAGE_KEYS:
                    metric = 'nativePageKeyDownToDwmUpperBound'
                    if action.get('event') != 'native-key-down' or action.get('key') != PAGE_KEYS[event['inputVirtualKey']]:
                        issues.append('native key does not match framework action')
                    if not issues:
                        pages.append(latency)
                elif event.get('inputMessage') == 0x201 and not first_reader_seen:
                    metric = 'firstReaderOpenMouseDownToDwmUpperBound'
                    if action.get('event') != 'native-pointer-up':
                        issues.append('reader open is not linked to actual pointer action')
                    if not issues:
                        opens.append(latency)
                        first_reader_seen = True
                elif event.get('inputMessage') == 0x201 and identity in reopen_inputs:
                    metric = 'operatorAttributedReopenMouseDownToDwmUpperBound'
                    if action.get('event') != 'native-pointer-up':
                        issues.append('reopen is not linked to actual pointer action')
                    if not issues:
                        reopens.append(latency)
                else:
                    metric = 'unclassifiedReaderUpdate'
                    issues.append('reopen/pointer updates require separate operator attribution; not silently called a page turn')
                if not issues:
                    seen.add(identity)
            else:
                excluded.append({'sequence': event['sequence'], 'reasons': ['unknown measurement label']})
                continue
            if issues:
                excluded.append({'sequence': event['sequence'], 'metric': metric, 'reasons': issues})
            else:
                included.append({'sequence': event['sequence'], 'metric': metric, 'milliseconds': latency,
                                 'nativeInputSequence': event.get('inputSequence'),
                                 'targetFrameNumber': event['targetFrameNumber'],
                                 'rasterFenceFrameNumber': event['rasterFenceFrameNumber'],
                                 'rasterFenceArrivalUtcMicros': event['rasterFenceArrivalUtcMicros'],
                                 'rasterFenceWaitMicros': event['rasterFenceWaitMicros'],
                                 'upperBoundIncludesReleaseTimingReportBatchDelay': True,
                                 'foregroundAtRequest': event['foregroundAtRequest'],
                                 'activationWaitIncluded': not event['foregroundAtRequest']})
        require(not any(row['event'] == 'blocked-network-attempt' for row in rows), 'Observer blocked an unexpected API request')
        errors = [row for row in rows if row['event'] == 'native-dwm-error']
        closed = [row for row in rows if row['event'] == 'observer-closed']
        log_complete = len(closed) == 1 and rows[-1]['event'] == 'observer-closed' and len(rows) < 8192
        aggregate_eligible = not errors and len(rows) < 8192
        if aggregate_eligible:
            all_startup.extend(startup)
            all_creation.extend(creation)
            all_open.extend(opens)
            all_reopen.extend(reopens)
            all_pages.extend(pages)
        peaks = launch_record.get('peaks', {})
        memory_log = owned_file(root, f'ordinary-perf-memory-{run}.jsonl')
        memory_rows = json_lines(memory_log)
        require(len(memory_rows) == launch_record.get('samples') and memory_rows, 'Memory sampling evidence missing')
        require([row.get('sample') for row in memory_rows] == list(range(len(memory_rows))), 'Memory sample sequence gap')
        require(all(max(row[key] for row in memory_rows) == peaks[key] for key in
                    ['workingSetBytes', 'privateCommitBytes', 'osPeakWorkingSetBytes', 'osPeakPrivateCommitBytes']), 'Memory peak differs from raw samples')
        lifetime_complete = launch_record.get('lifetimePeakCaptureComplete') is True
        if lifetime_complete:
            require(launch_record.get('finalMemorySample') == len(memory_rows) - 1
                    and memory_rows[-1].get('phase') == 'after-process-exit'
                    and memory_rows[-1].get('processExitCodeBeforeQuery') == launch_record['exitCode'],
                    'Whole-lifetime peak lacks an explicit successful query after observed process exit')
        summaries.append({'runId': run, 'pid': launch_record['pid'], 'cacheState': launch_record['cacheState'],
                          'startup': distribution(startup), 'firstReaderOpen': distribution(opens),
                          'osProcessCreationUtcToDwm': distribution(creation),
                          'operatorAttributedReaderReopen': distribution(reopens),
                          'pageInput': distribution(pages), 'excludedNativeFrames': excluded,
                          'includedNativeFrames': included,
                          'aggregateEligible': aggregate_eligible,
                          'completeLog': log_complete, 'closeMarkerSeen': bool(closed), 'observerLimitReached': len(rows) >= 8192,
                          'completeMeasurement': aggregate_eligible and log_complete and lifetime_complete
                                                 and bool(startup) and bool(opens) and bool(pages),
                          'releaseBundleFilesSha256': bundle['filesSha256'],
                          'externalUiObservations': observations or None,
                          'nativeErrors': errors,
                          'frameworkFrameTimingSample': {
                              key: distribution([row[key] / 1000 for row in rows
                                                 if row['event'] == 'frame-timing' and type(row.get(key)) is int])
                              for key in ['buildMicros', 'rasterMicros', 'totalSpanMicros']
                          },
                          'frameworkFrameTimingMeaning': 'Sampled first20 frames and input-adjacent callbacks; arrival correlation only, no whole-session FPS/jank or OS-present claim',
                          'osLifetimePeakWorkingSetMiB': peaks['osPeakWorkingSetBytes'] / 1048576,
                          'osLifetimePeakPrivateCommitMiB': peaks['osPeakPrivateCommitBytes'] / 1048576,
                          'lifetimePeakCaptureComplete': lifetime_complete,
                          'memoryScope': launch_record['memoryScope'],
                          'evidence': [{'name': path.name, 'sha256': digest(path)} for path in [launch_file, log, memory_log]]})
    require(len(exe_hashes) == 1, 'Cannot pool different ordinary executable versions')
    require(len(bundle_hashes) == 1, 'Cannot pool different complete ordinary release bundles')
    with closing(sqlite3.connect(owned_file(root, 'reader.sqlite').as_uri() + '?mode=ro', uri=True)) as connection:
        db_check(connection)
        for table in ['api_profiles', 'ai_explanations', 'ai_usage_attempts', 'analysis_jobs']:
            require(connection.execute('SELECT count(*) FROM ' + table).fetchone()[0] == 0, 'Unexpected AI state in performance workload')
    result = {'format': 'ordinary-perf-summary-v058', 'syntheticOnly': True, 'createdUtc': utc(),
              'root': str(root), 'exeSha256': next(iter(exe_hashes)), 'workload': {'books': 1000, 'mainSourceUtf16Units': value['sourceUnits']},
              'releaseBundleManifestSha256': next(iter(bundle_hashes))[0],
              'releaseBundleFilesSha256': next(iter(bundle_hashes))[1],
              'processStartup': distribution(all_startup), 'firstReaderOpen': distribution(all_open),
              'osProcessCreationUtcToDwm': distribution(all_creation),
              'operatorAttributedReaderReopen': distribution(all_reopen),
              'nativePageInput': distribution(all_pages), 'runs': summaries,
              'maximumOsLifetimePrivateCommitMiB': max(run['osLifetimePeakPrivateCommitMiB'] for run in summaries),
              'privateCommitSoftTargetMiB': 250,
              'privateCommitSoftTargetMet': (all(run['osLifetimePeakPrivateCommitMiB'] <= 250 for run in summaries)
                                             if all(run['lifetimePeakCaptureComplete'] and run['aggregateEligible']
                                                    for run in summaries) else None),
              'meaning': 'External pre-CreateProcess QPC or actual native message to an extra ordinary Flutter frame then DwmFlush queued-application-surface completion. Conservative upper bound, not photons. OS FILETIME process-creation latency reported separately with UTC/QPC consistency check.',
              'qualification': 'Only foreground at arm/completion, visible/nonminimized/on-screen/uncloaked, successful DWM and linked actual-input samples included. Foreground wait at request is included and disclosed. Every rejected sample retained; native DWM errors invalidate the entire run.',
              'cacheState': 'Cold application processes; OS cache not evicted. Preparation/setup/repeated runs may warm disk/page caches.',
              'limitations': ['Observer and100ms memory sampler overhead included; no forced GC or scheduleWarmUpFrame',
                              'No process-tree aggregate memory claim', 'Actual UI input, displayed pixels, operability and reopen attribution require separate operator evidence',
                              'No physical Android or other-device extrapolation', 'Small sample sets do not establish population tail latency'],
              'visualReviewPerformedByThisTool': False, 'physicalAndroidTested': False, 'realRequests': 0}
    result['completeMeasurement'] = all(run['completeMeasurement'] for run in summaries)
    result['externalUiObservationsSha256'] = operator_hash
    json_write(args.output, result)
    print(json.dumps({'summarized': True, 'runs': len(runs), 'startupSamples': len(all_startup),
                      'pageSamples': len(all_pages), 'output': str(args.output)}))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    for name, action in [('prepare', prepare), ('seal-bundle', seal_bundle), ('seal-setup', seal_setup), ('launch', launch), ('summarize', summarize)]:
        command = commands.add_parser(name)
        if name != 'seal-bundle':
            command.add_argument('--root', type=Path, required=True)
        command.set_defaults(action=action)
        if name == 'seal-bundle':
            command.add_argument('--exe', type=Path, required=True)
            command.add_argument('--expected-exe-sha256', required=True)
            command.add_argument('--output', type=Path, required=True)
        if name == 'launch':
            command.add_argument('--exe', type=Path, required=True)
            command.add_argument('--expected-exe-sha256', required=True)
            command.add_argument('--expected-bundle-manifest', type=Path, required=True)
            command.add_argument('--run-id', required=True)
            command.add_argument('--phase', choices=['setup', 'measurement'], required=True)
            command.add_argument('--mode', choices=['latency', 'cadence', 'boundary'], default='latency')
            command.add_argument('--timeout-seconds', type=int, default=600)
        if name == 'summarize':
            command.add_argument('--runs', nargs='*')
            command.add_argument('--output', type=Path, required=True)
            command.add_argument('--observations', help='Owned relative JSON from real UI operator; optional reopen attribution')
    args = parser.parse_args()
    args.action(args)


if __name__ == '__main__':
    main()
