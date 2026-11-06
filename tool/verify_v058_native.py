"""Independently verify owned058 native UI evidence; PNGs need human review.

No product library or secrets are opened. Paths supplied inside fixture/result
JSON are checked as data, not trusted as access authority. Both SQLite copies
and immutable original bytes are checked independently of result.verified.
"""
from __future__ import annotations

import argparse
import base64
from contextlib import contextmanager
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import zlib

from PIL import Image
from pypdf import PdfReader


CORE_SHOTS = [
    '01-batch-api-mode.png', '02-first-precommit-preview.png',
    '03-per-book-api-mode.png', '04-shelf-list-sort.png',
    '05-batch-group-tags.png', '06-author-classification.png',
    '07-real-cover-crop.png', '08-saved-cover.png',
    '09-reader-coordinated-theme.png', '10-panel-collapsed-stream.png',
    '11-toolbar-edge-chrome.png', '12-reopened-reader.png',
]
MARKDOWN_SHOTS = ['01-markdown-precommit.png', '02-markdown-structures.png',
                  '03-markdown-page-window.png']
RESTORED_API_SHOTS = [
    '01-restored-keyless-reader.png', '02-explicit-keyless-refused.png',
    '03-restored-api-edit.png', '04-restored-book-bind.png',
    '05-restored-explicit-response.png',
]
PDF_NAVIGATION_SHOTS = [
    '01-pdf-source-highlight.png',
    '02-pdf-highlight-expired-saved-mark.png',
    '03-pdf-returned-original-viewport.png',
]
PDF_NAVIGATION_SHA256 = '1e046d3a34f1d208c2ce76e1c1f394e604aee9a8c2f411ddb624dd5bf69f0cfe'


def require(value: bool, message: str) -> None:
    if not value:
        raise ValueError(message)


def digest(path: Path) -> str:
    result = hashlib.sha256()
    with path.open('rb') as stream:
        while chunk := stream.read(1048576):
            result.update(chunk)
    return result.hexdigest()


def no_alias(path: Path) -> Path:
    absolute = Path(os.path.abspath(path))
    resolved = absolute.resolve(strict=True)
    require(os.path.normcase(str(absolute)) == os.path.normcase(str(resolved)),
            f'Alias path refused: {absolute}')
    for item in (absolute, *absolute.parents):
        require(not item.is_symlink() and not (
            hasattr(item, 'is_junction') and item.is_junction()
        ), f'Symlink/junction refused: {item}')
    return resolved


def owned_root(path: Path) -> Path:
    root = no_alias(path)
    require(re.fullmatch(
        r'[CD]:/codex-toolchains/(?:builds|authoring)/bandu-build-v058[^/]*/'
        r'artifacts/integration/v1-completion-v058-[A-Za-z0-9_-]+',
        root.as_posix(), re.IGNORECASE,
    ) is not None, 'Only the explicitly owned058 native test tree is accepted')
    return root


def owned_file(root: Path, relative: str) -> Path:
    require(isinstance(relative, str) and relative and '\\' not in relative,
            'Expected a portable relative evidence path')
    candidate = Path(relative)
    require(not candidate.is_absolute() and '..' not in candidate.parts and ':' not in relative,
            f'Non-owned relative path: {relative}')
    path = no_alias(root / candidate)
    require(path.is_relative_to(root) and path.is_file(), f'Non-owned evidence: {relative}')
    return path


def read_json(path: Path) -> dict:
    require(path.stat().st_size <= 1048576, f'Oversized evidence JSON: {path.name}')
    value = json.loads(path.read_text(encoding='utf-8-sig'),
                       parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
    require(isinstance(value, dict), f'Object required: {path.name}')
    return value


@contextmanager
def db_open(path: Path):
    connection = sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True)
    connection.row_factory = sqlite3.Row
    try:
        require(connection.execute('PRAGMA integrity_check').fetchone()[0] == 'ok', 'SQLite integrity failure')
        require(not connection.execute('PRAGMA foreign_key_check').fetchall(), 'Foreign-key failure')
        require(connection.execute('PRAGMA user_version').fetchone()[0] == 32, 'Expected058 schema32')
        yield connection
    finally:
        connection.close()


def count(connection: sqlite3.Connection, table: str) -> int:
    require(table in {'books', 'ai_explanations', 'ai_usage_attempts', 'analysis_jobs', 'reports'},
            'Unexpected count table')
    return connection.execute(f'SELECT count(*) FROM {table}').fetchone()[0]


def utf16_units(text: str) -> int:
    return len(text.encode('utf-16-le')) // 2


def canonical_body(connection: sqlite3.Connection, book: int) -> str:
    parts = []
    cursor = 0
    for ordinal, row in enumerate(connection.execute(
        'SELECT ordinal,start,body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,),
    )):
        require(row['ordinal'] == ordinal and row['start'] == cursor, 'Broken original coordinates')
        parts.append(row['body'])
        cursor += utf16_units(row['body'])
    source = ''.join(parts)
    require(connection.execute('SELECT units FROM books WHERE id=?', (book,)).fetchone()[0] == cursor,
            'Book unit count differs from canonical source')
    return source


def screenshots(root: Path, expected: list[str]) -> list[dict]:
    folder = no_alias(root / 'screenshots')
    require(folder.is_dir(), 'Screenshot directory missing')
    require(sorted(p.name for p in folder.iterdir()) == sorted(expected),
            'Screenshot set differs from the independent expected list')
    evidence = []
    for name in expected:
        path = owned_file(root, f'screenshots/{name}')
        with Image.open(path) as image:
            image.load()
            require(image.format == 'PNG' and image.width >= 640 and image.height >= 360,
                    f'Invalid native frame: {name}')
            evidence.append({'name': name, 'sha256': digest(path),
                             'width': image.width, 'height': image.height})
    return evidence


def core_audit(root: Path, fixture: dict, result: dict) -> dict:
    require(fixture.get('expectedScreenshots') == CORE_SHOTS, 'Fixture screenshot contract changed')
    require(result.get('screenshots') == CORE_SHOTS, 'Native run did not reach every expected state')
    alpha, beta = fixture.get('alphaId'), fixture.get('betaId')
    require(type(alpha) is int and type(beta) is int and alpha > 0 and beta > 0 and alpha != beta,
            'Invalid fixture book identities')
    database_files = ['precommit-first.sqlite', 'precommit-second.sqlite', 'final-proof.sqlite', 'reader.sqlite']
    for name, expected in [('precommit-first.sqlite', 0), ('precommit-second.sqlite', 1)]:
        with db_open(owned_file(root, name)) as connection:
            require(count(connection, 'books') == expected, 'Precommit canonical-row violation')
            for table in ['ai_explanations', 'ai_usage_attempts', 'analysis_jobs', 'reports']:
                require(count(connection, table) == 0, f'Premature work in {table}')
            if expected:
                require(connection.execute('SELECT book_id FROM analysis_settings').fetchone()[0] == alpha,
                        'Unexpected first imported source')
                require(connection.execute('SELECT mode FROM analysis_settings WHERE book_id=?',
                                           (alpha,)).fetchone()[0] == 'none', 'Shared analysis choice not saved')
                settings = json.loads(connection.execute(
                    'SELECT config FROM companion_settings WHERE book_id=?', (alpha,),
                ).fetchone()[0])
                require(settings['profileId'] == 'native-a', 'Shared API choice not saved')

    comparisons = []
    originals = []
    for database in ['final-proof.sqlite', 'reader.sqlite']:
        with db_open(owned_file(root, database)) as connection:
            require(count(connection, 'books') == 2, 'Expected exactly two UI-imported books')
            require(count(connection, 'analysis_jobs') == 0 and count(connection, 'reports') == 0,
                    'Import started analysis/report work')
            rows = []
            for role, book, profile, mode in [('alpha', alpha, 'native-a', 'none'),
                                              ('beta', beta, 'native-b', 'full')]:
                row = dict(connection.execute('SELECT * FROM books WHERE id=?', (book,)).fetchone())
                require(row['kind'] == 'text' and row['state'] == 'ready', 'Unexpected renderer/state')
                original = no_alias(Path(row['path']))
                require(original.parent == root / 'originals', 'Book refers to an unowned original')
                fixture_path = owned_file(root, fixture['sourceFixturePaths'][role])
                fingerprint = connection.execute('SELECT * FROM original_fingerprints WHERE book_id=?',
                                                 (book,)).fetchone()
                require(fingerprint['name'] == fixture['sourceNames'][role], 'Original filename changed')
                require(digest(original) == digest(fixture_path) == fingerprint['sha256'], 'Original SHA mismatch')
                require(original.stat().st_size == fingerprint['bytes'] == fixture_path.stat().st_size,
                        'Original byte count mismatch')
                body = canonical_body(connection, book)
                require(body == fixture_path.read_bytes().decode('utf-8'), 'Canonical original rewritten')
                require('广告' in body, 'Raw filter target disappeared from canonical source')
                options = json.loads(connection.execute('SELECT config FROM reading_options WHERE book_id=?',
                                                        (book,)).fetchone()[0])
                require(any(rule['text'] == '广告' for rule in options['textFilters']), 'Shared filter missing')
                settings = json.loads(connection.execute('SELECT config FROM companion_settings WHERE book_id=?',
                                                         (book,)).fetchone()[0])
                require(settings['profileId'] == profile, 'Per-book API mapping mismatch')
                require(connection.execute('SELECT mode FROM analysis_settings WHERE book_id=?',
                                           (book,)).fetchone()[0] == mode, 'Per-book analysis choice mismatch')
                metadata = dict(connection.execute('SELECT * FROM book_library WHERE book_id=?', (book,)).fetchone())
                require(metadata['group_name'] == fixture['expectedGroup'], 'Batch group mismatch')
                tags = [r[0] for r in connection.execute('SELECT tag FROM shelf_tags WHERE book_id=? ORDER BY tag', (book,))]
                require(fixture['expectedTag'] in tags, 'Batch tag missing')
                if role == 'alpha':
                    require(row['title'] == fixture['expectedTitle'] and metadata['author'] == fixture['expectedAuthor'],
                            'Title/author edit missing')
                    require(metadata['content_type'] == 'report', 'Logical type edit missing')
                    require(options['background'] == 0xff181c20 and options['foreground'] == 0xffdfe4e0,
                            'Night palette not persisted')
                    experience = options['experience']
                    require(experience['panelExpanded'] is False and experience['toolbarCollapsed'] is True
                            and experience['chromeHidden'] is True, 'Reader collapse/reopen state missing')
                    cover = owned_file(root, 'covers/' + metadata['cover'])
                    with Image.open(cover) as image:
                        image.load()
                        require(image.format == 'PNG' and image.size == (320, 480), 'Invalid cropped cover')
                    require(digest(cover) != digest(owned_file(root, fixture['coverFixture'])), 'Cover was not transformed')
                else:
                    require(metadata['content_type'] == 'novel' and metadata['author'] == '',
                            'Unselected book metadata was overwritten')
                    require(options.get('background', 0) == 0, 'Other book palette was changed')
                rows.append({'book': row, 'metadata': metadata, 'options': options,
                             'settings': settings, 'tags': tags, 'bodySha256': hashlib.sha256(body.encode()).hexdigest()})
                if database == 'final-proof.sqlite':
                    originals.append({'role': role, 'bookId': book, 'sha256': digest(original),
                                      'bytes': original.stat().st_size, 'canonicalUtf16Units': utf16_units(body)})
            explanations = [dict(row) for row in connection.execute('SELECT * FROM ai_explanations')]
            require(len(explanations) == 1 and explanations[0]['book_id'] == alpha
                    and explanations[0]['status'] == 'complete', 'Expected one completed manual explanation')
            explanation = explanations[0]
            require('面板收起后流式回答仍然保留' in explanation['content'], 'Collapsed response lost final output')
            body = canonical_body(connection, alpha)
            source = body.encode('utf-16-le')[explanation['start'] * 2:explanation['end'] * 2].decode('utf-16-le')
            require(explanation['source'] == source, 'Explanation source coordinates changed')
            require(count(connection, 'ai_usage_attempts') == 1, 'Unexpected automatic/repeated transport attempts')
            calls = result.get('mockCalls')
            require(isinstance(calls, list) and len(calls) == 1 and calls[0]['profile'] == 'native-a'
                    and calls[0]['source'] == source.replace('广告', ''), 'Mock packet differs from filtered canonical source')
            comparisons.append({'rows': rows, 'explanations': explanations})
    require(comparisons[0] == comparisons[1], 'Final snapshot differs from closed canonical database')
    require(result.get('requestFactories') == 1 and result.get('realApiRequests') == 0,
            'Native transport fixture did not remain exactly one mock request')
    preferences = read_json(owned_file(root, 'device-shelf-view.json'))
    require(preferences.get('list') is True and preferences.get('order') == 'recent', 'Device shelf view not remembered')
    return {'scenario': 'completion-core', 'originals': originals,
            'databases': [{'name': name, 'sha256': digest(owned_file(root, name))} for name in database_files],
            'screenshots': screenshots(root, CORE_SHOTS), 'canonicalRowsAndFinalSnapshotCompared': True,
            'precommitCanonicalRows': [0, 1], 'completedManualMockRequests': 1,
            'automaticAnalysisJobs': 0, 'realApiRequests': 0}


def source_slice(source: str, start: int, end: int) -> str:
    require(type(start) is int and type(end) is int and 0 <= start <= end <= utf16_units(source),
            'Invalid canonical UTF16 span')
    return source.encode('utf-16-le')[start * 2:end * 2].decode('utf-16-le')


def markdown_index(value: str) -> dict:
    require(isinstance(value, str) and value.startswith('md2:') and len(value) <= 262144,
            'Expected compact bounded Markdown index')
    decoder = zlib.decompressobj()
    data = decoder.decompress(base64.b64decode(value[4:], validate=True), 262145)
    require(len(data) <= 262144 and decoder.eof and not decoder.unused_data
            and not decoder.unconsumed_tail, 'Oversized or trailing Markdown index')
    result = json.loads(data.decode('utf-8'))
    require(isinstance(result, dict) and all(isinstance(result.get(key), list)
                                          for key in ['s', 'r', 'h', 'i', 'b']),
            'Invalid Markdown overlay shape')
    require(len(result['s']) <= 256 and all(len(result[key]) <= 4096 for key in ['r', 'h', 'i', 'b']),
            'Unbounded Markdown index')
    return result


def markdown_table_alignment(structures: list[dict], table_start: int) -> None:
    """A streamed header precedes its separator; resolve the table's alignment.

    The emitter deliberately does not rewrite that earlier immutable row. The
    renderer resolves alignment from the following confirmed separator, which
    this independent check requires to retain all ten source columns.
    """
    rows = [b for b in structures if b['kind'] == 'tableRow']
    separators = [b for b in structures if b['kind'] == 'tableSeparator']
    expected = ['left', 'center', 'right'] + ['left'] * 7
    require(bool(rows) and rows[0]['header'] is True and rows[0]['row'] == 0,
            'Header metadata missing')
    require(len(separators) == 1 and separators[0]['tableId'] == table_start
            and separators[0]['confirmed'] is True
            and separators[0]['alignments'] == expected,
            'Confirmed table separator/alignment metadata missing')
    require(rows[0]['alignments'] == expected or (
        rows[0]['confirmed'] is False and rows[0]['alignments'] == []),
        'Invalid provisional header alignment')
    require(all(row['confirmed'] is True and row['alignments'] == expected
                and row['header'] is False for row in rows[1:]),
            'Body row alignment differs from its source separator')


def markdown_audit(root: Path, fixture: dict, result: dict) -> dict:
    require(fixture.get('expectedScreenshots') == MARKDOWN_SHOTS
            and result.get('screenshots') == MARKDOWN_SHOTS, 'Markdown frame contract changed')
    book = fixture.get('bookId')
    require(type(book) is int and book > 0, 'Invalid Markdown book')
    source_file = owned_file(root, 'fixtures/source.md')
    asset_file = owned_file(root, 'fixtures/local-page.png')
    source = source_file.read_text(encoding='utf-8')
    table_start = utf16_units(source[:source.index('| 角色 |')])
    selected_text = '银狐00🦊'
    selected_start = utf16_units(source[:source.index(selected_text)])
    selected_end = selected_start + utf16_units(selected_text)
    require(fixture.get('tableStart') == table_start and fixture.get('selectedText') == selected_text
            and fixture.get('selectedStart') == selected_start and fixture.get('selectedEnd') == selected_end,
            'Markdown source fixture coordinates changed')
    with db_open(owned_file(root, 'precommit-first.sqlite')) as connection:
        require(count(connection, 'books') == 0, 'Markdown published before review confirmation')
        for table in ['ai_explanations', 'ai_usage_attempts', 'analysis_jobs', 'reports']:
            require(count(connection, table) == 0, f'Precommit side effect: {table}')
    logical_copies = []
    structures = []
    original = None
    for name in ['final-proof.sqlite', 'reader.sqlite']:
        with db_open(owned_file(root, name)) as connection:
            require(count(connection, 'books') == 1, 'Unexpected Markdown book count')
            row = dict(connection.execute('SELECT * FROM books WHERE id=?', (book,)).fetchone())
            require(row['state'] == 'ready' and row['kind'] == 'text', 'Markdown source not ready')
            original = no_alias(Path(row['path']))
            require(original.is_file() and original.is_relative_to(no_alias(root / 'originals')),
                    'Markdown original outside owned fixture')
            require(digest(original) == digest(source_file), 'Markdown original byte identity changed')
            fingerprint = dict(connection.execute('SELECT * FROM original_fingerprints WHERE book_id=?', (book,)).fetchone())
            require(fingerprint['name'] == '结构原文.md' and fingerprint['format'] == 'md'
                    and fingerprint['sha256'] == digest(source_file)
                    and fingerprint['bytes'] == source_file.stat().st_size, 'Markdown fingerprint mismatch')
            require(canonical_body(connection, book) == source, 'Markdown canonical text was rewritten')
            require(connection.execute('SELECT version FROM markdown_format WHERE book_id=?',
                                       (book,)).fetchone()[0] == 3, 'Structural Markdown version not persisted')
            configs = []
            decoded_structures = []
            for overlay in connection.execute('SELECT m.ordinal,m.config,b.start,b.body FROM markdown_blocks m '
                                             'JOIN blocks b ON b.book_id=m.book_id AND b.ordinal=m.ordinal '
                                             'WHERE m.book_id=? ORDER BY m.ordinal', (book,)):
                config = markdown_index(overlay['config'])
                configs.append([overlay['ordinal'], overlay['config']])
                for block in config['b']:
                    require(isinstance(block, list) and len(block) == 12, 'Invalid v3 Markdown block shape')
                    start = overlay['start'] + block[0]
                    end = start + block[1]
                    require(overlay['start'] <= start < end <= overlay['start'] + utf16_units(overlay['body']),
                            'Markdown structure outside its canonical block')
                    require(block[2] in ['quote', 'list', 'tableRow', 'tableSeparator'], 'Unexpected structure kind')
                    cells = []
                    for offset, length in block[9]:
                        require(type(offset) is int and type(length) is int and offset >= 0 and length >= 0
                                and start + offset + length <= end, 'Invalid source cell span')
                        cells.append([start + offset, start + offset + length])
                    decoded_structures.append({'kind': block[2], 'start': start, 'end': end,
                                               'tableId': block[5], 'row': block[6], 'header': block[7],
                                               'confirmed': block[8],
                                               'cells': cells, 'marker': block[4], 'alignments': block[10],
                                               'quoteDepth': block[11]})
            require(any(b['kind'] == 'quote' for b in decoded_structures), 'Source quote metadata missing')
            require(any(b['kind'] == 'list' and b['marker'] == '1.' for b in decoded_structures)
                    and any(b['kind'] == 'list' and b['quoteDepth'] > 0 for b in decoded_structures),
                    'Ordered or quoted list metadata missing')
            table_rows = [b for b in decoded_structures if b['kind'] == 'tableRow']
            require(len(table_rows) == 37 and all(b['tableId'] == table_start and len(b['cells']) == 10
                                                for b in table_rows), 'Table source row/cell catalog mismatch')
            markdown_table_alignment(decoded_structures, table_start)
            require(any(start == selected_start and end == selected_end
                        for b in table_rows for start, end in b['cells']), 'Selected cell coordinates not in metadata')
            quotes = [dict(row) for row in connection.execute('SELECT * FROM quotes WHERE book_id=?', (book,))]
            require(len(quotes) == 1 and quotes[0]['start'] == selected_start and quotes[0]['end'] == selected_end
                    and quotes[0]['body'] == source_slice(source, selected_start, selected_end) == selected_text,
                    'Native mouse selection did not persist exact original coordinates')
            assets = connection.execute('SELECT * FROM markdown_assets WHERE book_id=?', (book,)).fetchall()
            require(len(assets) == 1 and assets[0]['target'] == 'local-page.png'
                    and assets[0]['bytes'] == asset_file.read_bytes()
                    and assets[0]['sha256'] == digest(asset_file), 'Local Markdown image byte identity changed')
            for table in ['ai_explanations', 'ai_usage_attempts', 'analysis_jobs', 'reports']:
                require(count(connection, table) == 0, f'Markdown reading created automatic side effects: {table}')
            require(connection.execute('SELECT mode FROM analysis_settings WHERE book_id=?', (book,)).fetchone()[0] == 'none',
                    'Markdown explicit no-analysis option not persisted')
            logical_copies.append({'book': row, 'fingerprint': fingerprint, 'configs': configs, 'quotes': quotes,
                                   'assetSha256': assets[0]['sha256'], 'structures': decoded_structures})
            structures = decoded_structures
    require(logical_copies[0] == logical_copies[1], 'Markdown final snapshot differs from canonical database')
    require(result.get('requestFactories') == 0 and result.get('realApiRequests') == 0, 'Unexpected Markdown transport')
    windows = result.get('tableWindows')
    require(isinstance(windows, list) and [w.get('name') for w in windows] == ['initial', 'next-row-and-column'],
            'Missing native table navigation states')
    unseen_row = utf16_units(source[:source.index('银狐25🦊')])
    unseen_column = utf16_units(source[:source.index('未显示列00')])
    for index, window in enumerate(windows):
        require(type(window.get('mountedRows')) is int and 0 < window['mountedRows'] <= 12
                and type(window.get('mountedColumns')) is int and 0 < window['mountedColumns'] <= 8,
                'Native table mounted an unbounded page')
        ranges = window.get('visibleRanges')
        require(isinstance(ranges, list) and ranges, 'Missing actual viewport range sample')
        forbidden = [(unseen_row, unseen_row + utf16_units('银狐25🦊'))]
        forbidden.append((unseen_column, unseen_column + utf16_units('未显示列00')) if index == 0
                         else (selected_start, selected_end))
        for a, b in ranges:
            source_slice(source, a, b)
            require(all(b <= c or a >= d for c, d in forbidden), 'Unmounted table cell granted visible source permission')
    return {'scenario': 'markdown-source', 'canonicalUtf16Units': utf16_units(source),
            'originalSha256': digest(original), 'localAssetSha256': digest(asset_file),
            'structureKinds': sorted(set(block['kind'] for block in structures)),
            'tableRows': 37, 'sourceColumns': 10, 'nativeMountedLimits': {'rows': 12, 'columns': 8},
            'exactMouseQuote': {'start': selected_start, 'end': selected_end, 'text': selected_text},
            'precommitCanonicalRows': 0, 'automaticAnalysisJobs': 0, 'realApiRequests': 0,
            'canonicalRowsAndFinalSnapshotCompared': True,
            'databases': [{'name': name, 'sha256': digest(owned_file(root, name))}
                          for name in ['precommit-first.sqlite', 'final-proof.sqlite', 'reader.sqlite']],
            'screenshots': screenshots(root, MARKDOWN_SHOTS)}


def restored_api_audit(root: Path, fixture: dict, result: dict) -> dict:
    require(fixture.get('expectedScreenshots') == RESTORED_API_SHOTS
            and result.get('screenshots') == RESTORED_API_SHOTS,
            'Restored API frame contract changed')
    book, profile = fixture.get('bookId'), fixture.get('profileId')
    require(type(book) is int and book > 0 and isinstance(profile, str)
            and re.fullmatch(r'[A-Za-z0-9_-]+', profile) and profile != 'same',
            'Restored source/profile identities were not remapped')
    active_relative = fixture.get('activeLibrary')
    require(isinstance(active_relative, str) and active_relative.startswith('local/')
            and '\\' not in active_relative and ':' not in active_relative
            and '..' not in Path(active_relative).parts,
            'Active library is outside the explicit restore fixture')
    active = no_alias(root / active_relative)
    require(active.is_dir() and active.is_relative_to(root / 'local'),
            'Active library was not an owned local restore')
    source_file = owned_file(root, 'fixtures/source.txt')
    source = source_file.read_bytes().decode('utf-8')
    require(source == '第一章 石桥\n银狐在桥边等候旅人。\n林舟拿着地图走近石桥。',
            'Restored API synthetic source changed')
    databases = ['prebind-proof.sqlite', 'postbind-proof.sqlite',
                 'final-proof.sqlite', active_relative + '/reader.sqlite']
    final_comparisons = []
    originals = []
    for index, relative in enumerate(databases):
        with db_open(owned_file(root, relative)) as connection:
            require(count(connection, 'books') == 1 and count(connection, 'analysis_jobs') == 0
                    and count(connection, 'reports') == 0, 'Restore/binding started unintended AI work')
            row = dict(connection.execute('SELECT * FROM books WHERE id=?', (book,)).fetchone())
            require(row['title'] == '恢复后的银狐' and row['kind'] == 'text'
                    and row['state'] == 'ready', 'Restored source identity changed')
            original = no_alias(Path(row['path']))
            require(original.is_relative_to(active / 'originals')
                    and digest(original) == digest(source_file), 'Restored original bytes/path changed')
            require(canonical_body(connection, book) == source,
                    'Restored original canonical coordinates changed')
            fingerprint = dict(connection.execute('SELECT * FROM original_fingerprints WHERE book_id=?',
                                                   (book,)).fetchone())
            require(fingerprint['name'] == 'source.txt' and fingerprint['format'] == 'txt'
                    and fingerprint['sha256'] == digest(source_file)
                    and fingerprint['bytes'] == source_file.stat().st_size,
                    'Restored source fingerprint changed')
            settings = json.loads(connection.execute('SELECT config FROM companion_settings WHERE book_id=?',
                                                     (book,)).fetchone()[0])
            require(settings['profileId'] == profile and settings['recall'] is False,
                    'Restored book did not retain/explicitly save its mapped API')
            pool = {entry['id']: json.loads(entry['config']) for entry in
                    connection.execute('SELECT id,config FROM api_profiles')}
            require(set(pool) == {'same', profile}
                    and pool['same']['model'] == 'local-model'
                    and pool['same']['baseUrl'] == 'https://local.invalid/v1'
                    and pool[profile]['model'] == 'restored-model'
                    and pool[profile]['baseUrl'] == 'https://example.invalid/v1',
                    'Restored API collided with local pool metadata')
            history = [dict(entry) for entry in connection.execute(
                'SELECT * FROM ai_explanations ORDER BY id')]
            old = [entry for entry in history if entry['content'] == '中断前的输出仍保留']
            require(len(old) == 1 and old[0]['status'] == 'paused'
                    and old[0]['book_id'] == book and old[0]['start'] == 0 and old[0]['end'] == 6
                    and old[0]['source'] == source_slice(source, 0, 6),
                    'Restored partial history was lost, resumed or rebound to other source')
            usage = [dict(entry) for entry in connection.execute(
                'SELECT * FROM ai_usage_attempts ORDER BY id')]
            if index < 2:
                require(len(history) == 1 and not usage,
                        'Keyless attempt or API/book setting save triggered paid work')
            else:
                complete = [entry for entry in history if entry['status'] == 'complete']
                require(len(history) == 2 and len(complete) == 1
                        and complete[0]['content'] == '恢复后手动请求成功。'
                        and complete[0]['book_id'] == book, 'Expected one new explicit complete explanation')
                entry = complete[0]
                require(entry['source'] == source_slice(source, entry['start'], entry['end']),
                        'Explicit restored request original coordinates mismatch')
                require(len(usage) == 1 and usage[0]['book_id'] == book
                        and usage[0]['profile_id'] == profile and usage[0]['model'] == 'restored-model'
                        and usage[0]['task'] == 'explanation' and usage[0]['state'] == 'complete'
                        and usage[0]['reported_total'] == 19,
                        'New explicit request ledger ownership/count/usage mismatch')
                calls = result.get('mockCalls')
                require(isinstance(calls, list) and len(calls) == 1
                        and calls[0]['profile'] == profile and calls[0]['model'] == 'restored-model',
                        'Native guarded request used another pool candidate')
                payload = json.loads(calls[0]['messages'][-1]['content'])
                require(payload.get('选文', payload.get('原文')) == entry['source'],
                        'Captured dispatch payload differs from persisted original proof')
                final_comparisons.append({'book': row, 'settings': settings, 'pool': pool,
                                          'history': history, 'usage': usage})
            originals.append({'database': relative, 'bookId': book,
                              'originalSha256': digest(original), 'canonicalUtf16Units': utf16_units(source)})
    require(final_comparisons[0] == final_comparisons[1],
            'Restored API final snapshot differs from closed active database')
    # Credentials are verified only by the executed native SystemKeyVault asserts.
    # This independent auditor never decrypts, opens or hashes credential files.
    require(result.get('realApiRequests') == 0
            and result.get('newRequestsDuringRestoreAndBinding') == 0
            and result.get('importedProfileInitiallyKeyless') is True
            and result.get('collidingLocalCredentialPreserved') is True
            and result.get('secondOperatingSystemProcessLaunchTested') is False,
            'Native restored API disclosure mismatch')
    return {
        'scenario': 'restored-api', 'bookId': book, 'mappedProfileId': profile,
        'databases': [{'name': name, 'sha256': digest(owned_file(root, name))}
                      for name in databases],
        'originals': originals, 'historyPausedAcrossRestoreAndBinding': True,
        'newCanonicalUsageBeforeBinding': 0, 'newCanonicalUsageAfterExplicitRequest': 1,
        'newReportedTokens': 19, 'oldLocalPoolPreserved': True,
        'realApiRequests': 0, 'credentialsReadOrHashedByAuditor': False,
        'nativeCredentialAssertions': 'SystemKeyVault native OS encrypt/decrypt; synthetic credentials only; not independently decrypted by this auditor',
        'sameProcessStoreAndAppReopenOnly': True,
        'screenshots': screenshots(root, RESTORED_API_SHOTS),
    }


def pdf_navigation_oracle() -> dict:
    """Fixed synthetic PDF: independent pypdf source, exact structured text.

    pdfrx-engine-0.6.1-structured-v1 emits no final page LF and reads the known
    90-degree page in geometric line order. These exact fixture transformations
    were cross-checked against the historical native structured-text probe;
    arbitrary whitespace/line permutations are deliberately not accepted.
    """
    source = Path(__file__).resolve().parent.parent
    expected_path = no_alias(source / 'test/fixtures/pdf/expected.json')
    pdf = no_alias(source / 'test/fixtures/pdf/mixed.pdf')
    expected = read_json(expected_path)
    require(expected.get('synthetic') is True and expected.get('pages') == 8
            and expected.get('sha256') == PDF_NAVIGATION_SHA256
            and digest(pdf) == PDF_NAVIGATION_SHA256, 'Trusted eight-page PDF oracle changed')
    reader = PdfReader(pdf)
    require(len(reader.pages) == 8, 'Trusted PDF page count changed')
    texts = expected.get('textByPage')
    require(isinstance(texts, list) and len(texts) == 8
            and all(isinstance(text, str) for text in texts), 'Invalid expected PDF text oracle')
    require([page.extract_text() or '' for page in reader.pages] == texts,
            'Independent PDF extraction differs from the fixed expected text')
    require(texts[4] == '' and 'RASTER_SECRET_NO_OCR_271828' not in ''.join(texts)
            and 'MIXED_VECTOR_TEXT_ONLY' in texts[5]
            and 'START A💡B😀C𝄞D END' in texts[7], 'Mixed/scanned/astral PDF oracle changed')
    pages = []
    cursor = 0
    for ordinal, (page, text) in enumerate(zip(reader.pages, texts)):
        require(not text or text.endswith('\n'), 'Expected one source extraction page terminator')
        structured = text.removesuffix('\n')
        if ordinal == 3:
            require(structured == 'Rotated page 4 - selection geometry\nROTATION_MARKER_90',
                    'Rotated fixed PDF source changed')
            structured = 'ROTATION_MARKER_90\nRotated page 4 - selection geometry'
        rotation = int(page.get('/Rotate', 0)) % 360
        width, height = float(page.mediabox.width), float(page.mediabox.height)
        if rotation in {90, 270}:
            width, height = height, width
        end = cursor + utf16_units(structured)
        pages.append({'ordinal': ordinal, 'start': cursor, 'end': end,
                      'hash': hashlib.sha256(structured.encode('utf-8')).hexdigest(),
                      'width': width, 'height': height, 'rotation': rotation,
                      'text': structured})
        cursor = end + (1 if structured else 0)
    canonical = ''.join(page['text'] + '\n' if page['text'] else '' for page in pages)
    require(cursor == utf16_units(canonical), 'Invalid independent PDF canonical oracle')
    return {'pages': pages, 'canonical': canonical, 'units': cursor,
            'sourceBytes': pdf.stat().st_size, 'oracleSha256': digest(expected_path),
            'sourceSha256': PDF_NAVIGATION_SHA256}


def pdf_navigation_observations(fixture: dict, result: dict, selection: dict) -> dict:
    """Validate captured native observations, without calling them SQL proof."""
    require(result.get('scenario') == 'pdf-navigation', 'PDF result scenario mismatch')
    for observed in (fixture.get('quote'), result.get('selectionBefore'), result.get('selectionAfter')):
        require(isinstance(observed, dict) and set(observed) == {'start', 'end', 'text'}
                and type(observed['start']) is int and type(observed['end']) is int
                and isinstance(observed['text'], str), 'Invalid canonical PDF selection observation')
    require(fixture.get('quote') == selection
            and result.get('selectionBefore') == selection
            and result.get('selectionAfter') == selection,
            'PDF fixture/native selection differs from the independently expected canonical quote')
    before, after = result.get('before'), result.get('afterReturn')
    require(isinstance(before, dict) and isinstance(after, dict), 'Missing raw PDF viewport observations')
    for position in (before, after):
        require(type(position.get('page')) is int and position['page'] == 6,
                'PDF native viewport must return to source page6')
        for key in ('fraction', 'xFraction', 'zoomRatio'):
            value = position.get(key)
            require(type(value) in {int, float} and math.isfinite(value),
                    f'Invalid finite PDF viewport observation: {key}')
        require(-10000 <= position['fraction'] <= 1
                and abs(position['xFraction']) <= 10000
                and 0 < position['zoomRatio'] <= 64, 'PDF viewport observation outside valid anchor bounds')
    require(abs(before['fraction'] - after['fraction']) <= .02
            and abs(before['xFraction'] - after['xFraction']) <= .02
            and abs(before['zoomRatio'] - after['zoomRatio']) <= .005,
            'PDF native return viewport exceeds the executed UI tolerance')
    flashed, saved_before, saved_after = (
        result.get('navigationHighlightRects'), result.get('savedHighlightRectsBefore'),
        result.get('savedHighlightRectsAfter'))
    require(all(type(value) is int and value > 0 for value in (flashed, saved_before, saved_after))
            and type(result.get('expiredNavigationHighlightRects')) is int
            and result['expiredNavigationHighlightRects'] == 0
            and saved_before == saved_after, 'PDF transient and saved highlight observations disagree')
    require(result.get('returnedWhileSecondHighlightActive') is True
            and result.get('cancelledBeforeNativeAdoption') is True
            and type(result.get('permissionChecksAcrossSqliteAwait')) is int
            and result['permissionChecksAcrossSqliteAwait'] >= 2,
            'PDF early return or permission revocation native assertions missing')
    require(type(result.get('requestFactories')) is int and result['requestFactories'] == 0
            and type(result.get('realApiRequests')) is int and result['realApiRequests'] == 0,
            'PDF navigation unexpectedly constructed or sent AI work')
    return {'before': before, 'afterReturn': after,
            'selectionBefore': result['selectionBefore'], 'selectionAfter': result['selectionAfter'],
            'navigationHighlightRects': flashed, 'expiredNavigationHighlightRects': 0,
            'savedHighlightRectsBefore': saved_before, 'savedHighlightRectsAfter': saved_after,
            'returnedWhileSecondHighlightActive': True, 'cancelledBeforeNativeAdoption': True,
            'permissionChecksAcrossSqliteAwait': result['permissionChecksAcrossSqliteAwait'],
            'evidenceBoundary': 'Values captured by executed native UI assertions; SQL cannot independently prove viewport pixels, selection handles or timed paint removal.'}


def pdf_navigation_audit(root: Path, fixture: dict, result: dict) -> dict:
    require(fixture.get('version') == '0.58.0+58' and fixture.get('schema') == 32,
            'PDF navigation fixture version/schema mismatch')
    require(fixture.get('expectedScreenshots') == PDF_NAVIGATION_SHOTS
            and result.get('screenshots') == PDF_NAVIGATION_SHOTS, 'PDF navigation frame contract changed')
    require(fixture.get('fixture') == 'fixtures/source.pdf'
            and fixture.get('sourceSha256') == PDF_NAVIGATION_SHA256
            and type(fixture.get('pages')) is int and fixture['pages'] == 8,
            'Unexpected PDF navigation source fixture')
    oracle = pdf_navigation_oracle()
    original_fixture = owned_file(root, 'fixtures/source.pdf')
    require(digest(original_fixture) == PDF_NAVIGATION_SHA256
            and type(fixture.get('sourceBytes')) is int
            and fixture['sourceBytes'] == original_fixture.stat().st_size == oracle['sourceBytes'],
            'PDF fixture full bytes changed')
    require(fixture.get('rawFileSha256') == {'fixtures/source.pdf': PDF_NAVIGATION_SHA256},
            'PDF raw-file evidence differs from the fixed source')
    original = owned_file(root, fixture.get('original'))
    require(original.parent == no_alias(root / 'originals') and original.suffix.lower() == '.pdf'
            and digest(original) == PDF_NAVIGATION_SHA256
            and original.stat().st_size == oracle['sourceBytes'], 'Managed PDF original full bytes changed')
    book = fixture.get('book')
    require(type(book) is int and book > 0, 'Invalid PDF navigation book identity')
    selection = {'start': oracle['pages'][0]['start'], 'end': oracle['pages'][0]['start'] + 20,
                 'text': source_slice(oracle['canonical'], 0, 20)}
    expected_gap = {'start': oracle['pages'][1]['start'], 'end': oracle['pages'][6]['start']}
    require(fixture.get('unreadGap') == expected_gap, 'PDF declared unread gap differs from independent page coordinates')
    observations = pdf_navigation_observations(fixture, result, selection)
    databases = ['before-navigation.sqlite', 'after-navigation.sqlite', 'reader.sqlite']
    exact_copies, database_evidence = [], []
    for name in databases:
        path = owned_file(root, name)
        with db_open(path) as connection:
            require(count(connection, 'books') == 1, 'Expected exactly one PDF navigation book')
            found = connection.execute('SELECT * FROM books WHERE id=?', (book,)).fetchone()
            require(found is not None, 'PDF navigation canonical book not found')
            row = dict(found)
            require(row['kind'] == 'pdf' and row['state'] == 'ready'
                    and no_alias(Path(row['path'])) == original,
                    'PDF navigation renderer/state/source binding changed')
            fingerprints = [dict(item) for item in connection.execute('SELECT * FROM original_fingerprints')]
            require(len(fingerprints) == 1 and fingerprints[0]['book_id'] == book
                    and fingerprints[0]['name'] == 'PDF 来源返回.pdf' and fingerprints[0]['format'] == 'pdf'
                    and fingerprints[0]['sha256'] == PDF_NAVIGATION_SHA256
                    and fingerprints[0]['bytes'] == oracle['sourceBytes'], 'PDF original fingerprint changed')
            documents = [dict(item) for item in connection.execute('SELECT * FROM pdf_documents')]
            require(len(documents) == 1, 'PDF index document count mismatch')
            document = documents[0]
            require(document['book_id'] == book and document['pages'] == document['indexed'] == 8
                    and document['status'] == 'complete' and document['error'] == ''
                    and document['algorithm'] == 'pdfrx-engine-0.6.1-structured-v1'
                    and document['source_path'] == row['path'], 'PDF index is incomplete or bound to another source/algorithm')
            pages = [dict(item) for item in connection.execute('SELECT * FROM pdf_pages ORDER BY ordinal')]
            require(len(pages) == 8, 'PDF complete eight-page index missing')
            for page, expected in zip(pages, oracle['pages']):
                require(page['book_id'] == book
                        and all(page[key] == expected[key] for key in ('ordinal', 'start', 'end', 'hash', 'rotation')),
                        f'PDF page canonical offset/hash/rotation mismatch: {expected["ordinal"]}')
                require(all(type(page[key]) in {int, float} and math.isfinite(page[key])
                            and abs(page[key] - expected[key]) < .001 for key in ('width', 'height')),
                        f'PDF page source dimensions mismatch: {expected["ordinal"]}')
            body = canonical_body(connection, book)
            require(body == oracle['canonical'] and row['units'] == document['units'] == oracle['units'],
                    'PDF whole canonical UTF16 text differs from trusted source extraction')
            blocks = [dict(item) for item in connection.execute('SELECT * FROM blocks ORDER BY ordinal')]
            require(len(blocks) == row['blocks'] == document['blocks'], 'PDF block/index totals disagree')
            quotes = [dict(item) for item in connection.execute('SELECT * FROM quotes ORDER BY id')]
            require(len(quotes) == 1 and quotes[0]['book_id'] == book
                    and {key: quotes[0][key] for key in ('start', 'end')} ==
                        {key: selection[key] for key in ('start', 'end')}
                    and quotes[0]['body'] == selection['text'], 'PDF saved quote source span/body changed')
            ranges = [dict(item) for item in connection.execute('SELECT * FROM read_ranges ORDER BY book_id,start')]
            require(all(item['book_id'] == book and type(item['start']) is int and type(item['end']) is int
                        and 0 <= item['start'] < item['end'] <= oracle['units'] for item in ranges),
                    'PDF read range outside canonical source')
            require(not any(item['start'] < expected_gap['end'] and item['end'] > expected_gap['start']
                            for item in ranges), 'PDF skipped page1..page6 gap was incorrectly granted read permission')
            for table in ('ai_explanations', 'ai_usage_attempts', 'analysis_jobs', 'reports'):
                require(count(connection, table) == 0, f'Unexpected PDF navigation AI work: {table}')
            exact_copies.append({'book': row, 'fingerprints': fingerprints, 'document': document,
                                 'pages': pages, 'blocks': blocks, 'quotes': quotes})
            database_evidence.append({'name': name, 'sha256': digest(path), 'schema': 32,
                                      'integrityAndForeignKeys': True, 'readRanges': ranges,
                                      'unreadGap': expected_gap, 'canonicalUtf16Units': oracle['units']})
    require(exact_copies[0] == exact_copies[1] == exact_copies[2],
            'PDF canonical/source/page/quote rows differ before navigation, after navigation or closed database')
    return {'scenario': 'pdf-navigation', 'bookId': book,
            'sourceSha256': PDF_NAVIGATION_SHA256, 'sourceBytes': oracle['sourceBytes'],
            'trustedExpectedJsonSha256': oracle['oracleSha256'],
            'independentSql': {'completePages': 8, 'canonicalUtf16Units': oracle['units'],
                               'fullTextAndEveryPageHashVerified': True, 'scannedPageOrdinal': 4,
                               'mixedTextPageOrdinal': 5, 'astralTextPageOrdinal': 7,
                               'beforeAfterClosedCanonicalRowsAndQuoteExactlyEqual': True,
                               'expectedQuote': selection, 'unreadGapWithoutAnyReadOverlap': expected_gap,
                               'aiRowsAndUsageAttempts': 0},
            'databases': database_evidence, 'nativeUiObservations': observations,
            'nativeUiObservationsIndependentlyProvenBySql': False,
            'screenshots': screenshots(root, PDF_NAVIGATION_SHOTS),
            'realApiRequests': 0, 'secondOperatingSystemProcessLaunchProven': False}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--native-root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    root = owned_root(args.native_root)
    source = Path(__file__).resolve().parent.parent
    require(re.fullmatch(r'[CD]:/codex-toolchains/authoring/bandu-build-v058-source',
                         source.as_posix(), re.IGNORECASE) is not None, 'Run the auditor from the058 authoring source')
    output_parent = no_alias(args.output.parent)
    require(output_parent == source / 'artifacts' and not args.output.exists(),
            'Audit output must be a new file in the058 source artifacts directory')
    fixture = read_json(owned_file(root, 'fixture.json'))
    result = read_json(owned_file(root, 'result.json'))
    require(fixture.get('syntheticOnly') is True and result.get('syntheticOnly') is True,
            'Only synthetic fixtures are supported')
    case_source = source / 'integration_test/v1_completion_reader_test.dart'
    require(fixture.get('integrationSourceSha256') == digest(case_source), 'Integration source differs from current expected source')
    for relative, expected in fixture['rawFileSha256'].items():
        require(digest(owned_file(root, relative)) == expected, f'Fixture bytes changed: {relative}')
    scenario = fixture.get('scenario')
    auditors = {'completion-core': core_audit, 'markdown-source': markdown_audit,
                'restored-api': restored_api_audit, 'pdf-navigation': pdf_navigation_audit}
    require(scenario in auditors, 'Unsupported native scenario')
    if scenario == 'pdf-navigation':
        helper = source / 'integration_test/reader_navigation_scenarios.dart'
        require(fixture.get('integrationHelperSha256') == digest(no_alias(helper)),
                'PDF native integration helper differs from current source')
    require(result.get('testWarmUpFramesWhilePumpWaits') is True,
            'Native UI test warm-up frames were not disclosed')
    audit = auditors[scenario](root, fixture, result)
    audit.update({'verified': True, 'scope': 'Independent SQLite/original/hash/PNG-format audit only',
                  'nativeRoot': str(root), 'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                  'integrationSourceSha256': digest(case_source),
                  'fixtureSha256': digest(owned_file(root, 'fixture.json')),
                  'resultSha256': digest(owned_file(root, 'result.json')),
                  'visualReview': 'Not performed by this tool; human review of all frames remains required',
                  'systemPickerOrPhysicalAndroidClaimed': False})
    audit['testWarmUpFramesWhilePumpWaits'] = True
    audit['ordinaryBinaryOsInputPerformanceOrPhotonLatencyProven'] = False
    args.output.write_text(json.dumps(audit, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(json.dumps({'verified': True, 'scenario': audit['scenario'],
                      'screenshots': len(audit['screenshots']), 'output': str(args.output)}))


if __name__ == '__main__':
    main()
