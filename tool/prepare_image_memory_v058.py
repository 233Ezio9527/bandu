"""Prepare fresh, owned PDF/comic complete-app inputs; never launch the app."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import zipfile

from pypdf import PdfReader

from generate_pdf_pressure import write_pdf

BENCH = Path('D:/codex-toolchains/benchmarks')
COMIC_MANIFEST = BENCH / 'comics-v018-full/manifest.json'
PDF_MANIFEST = BENCH / 'pdf-v019-full/manifest.json'
KNOWN = {
    'ordinary-1000.cbz': (504768933, '9d8a247bb4203a07f7cb57275087afd199ab6f77a3528e8d0f4c534f69069a4d'),
    'stress-10000.cbz': (2121754060, 'f5ecf024d7973d64c815cdaea1b8b2b2410dd47145169eb2b5143e17959cdaf6'),
    'pressure-10000.pdf': (2140740031, '0804761db3ef3f2c3d3510f4f4e0ac3b4b795e0d3d19d4ac331cbb67e77fe107'),
    'pressure-500.pdf': (253323029, '98d2d83608de6d1f65501532f3d1654b10b3e601572f8c2bdccc7a3a619cfc18'),
}


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def owned_new(path, prefix):
    assert path.parent.resolve() == BENCH.resolve() and path.name.startswith(prefix)
    assert not path.exists(), f'Use a new directory, preserving earlier evidence: {path}'
    path.mkdir()


def checked_source(book):
    path = Path(book['path'])
    expected_size, expected_sha = KNOWN[path.name]
    assert book['bytes'] == expected_size and book['sha256'] == expected_sha
    assert path.stat().st_size == expected_size and digest(path) == expected_sha
    return path


def audit_pdf(book):
    samples = []
    with Path(book['path']).open('rb') as stream, zipfile.ZipFile(book['source']) as archive:
        pdf = PdfReader(stream, strict=True)
        assert len(pdf.pages) == book['pages']
        for ordinal in [0, book['pages'] // 2, book['pages'] - 1]:
            page = pdf.pages[ordinal]
            text = page.extract_text()
            assert f'PDF PRESSURE SOURCE PAGE {ordinal + 1} OF {book["pages"]}' in text
            assert f'Page {ordinal + 1} line 12:' in text
            jpeg = page['/Resources']['/XObject']['/Im0'].get_data()
            source = archive.read(f'pages/page{ordinal + 1}.jpg')
            assert hashlib.sha256(jpeg).digest() == hashlib.sha256(source).digest()
            samples.append({'ordinal': ordinal, 'textUnits': len(text), 'jpegBytes': len(jpeg),
                            'jpegSha256': hashlib.sha256(jpeg).hexdigest()})
    return {'pages': book['pages'], 'samples': samples}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--suffix', default='r1')
    parser.add_argument('--reuse-inputs-r1', action='store_true',
                        help='Reuse fixed r1 JPEG-backed PDF and CBZ bytes; prepare only fresh v2 workload markers.')
    args = parser.parse_args()
    assert args.suffix and all(c in 'abcdefghijklmnopqrstuvwxyz0123456789-' for c in args.suffix)
    comics = json.loads(COMIC_MANIFEST.read_text(encoding='utf-8'))
    pdfs = json.loads(PDF_MANIFEST.read_text(encoding='utf-8'))
    assert comics['synthetic'] is True and pdfs['synthetic'] is True
    assert [b['pages'] for b in comics['books']] == [1000, 10000]
    comic_paths = [checked_source(book) for book in comics['books']]
    stress_pdf = pdfs['books'][1]
    assert stress_pdf['pages'] == 10000
    checked_source(stress_pdf)
    inputs = BENCH / f'pdf-v058-inputs-{args.suffix}'
    pdf_root = BENCH / f'pdf-v058-modes-{args.suffix}'
    comic_root = BENCH / f'comics-v058-modes-{args.suffix}'
    # A v2 run reuses the already fixed content and does not regenerate a more
    # convenient/padded source. Earlier markers and partial evidence stay put.
    assert all(not path.exists() for path in [pdf_root, comic_root])
    if args.reuse_inputs_r1:
        assert args.suffix != 'r1'
        inputs = BENCH / 'pdf-v058-inputs-r1'
        previous = json.loads((inputs / 'manifest.json').read_text(encoding='utf-8'))
        first = previous['books'][0]
        checked_source(first)
        assert first['pages'] == 500 and previous['books'][1] == stress_pdf
        audit = [audit_pdf(first), audit_pdf(stress_pdf)]
    else:
        assert not inputs.exists()
        owned_new(inputs, 'pdf-v058-inputs-')
        first = write_pdf(comic_paths[0], inputs / 'pressure-500.pdf', 500, 960, 1440)
        assert first['pages'] == 500 and first['bytes'] > 200_000_000
        audit = [audit_pdf(first), audit_pdf(stress_pdf)]
    manifest = {
        'synthetic': True, 'realRequests': 0,
        'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'generator': 'Existing streaming JPEG-backed PDF writer; first500 owned960x1440 JPEG images; no padding',
        'books': [first, stress_pdf], 'comicBooks': comics['books'],
        'inputManifestDigests': {str(path): digest(path) for path in [COMIC_MANIFEST, PDF_MANIFEST]},
        'knownWholeFileHashesVerified': list(KNOWN),
        'independentPdfAudit': {'reader': 'pypdf strict', 'samples': audit},
        'workloadExecuted': False,
    }
    if not args.reuse_inputs_r1:
        (inputs / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding='utf-8')
    for root, kind, books in [(pdf_root, 'pdf', [first, stress_pdf]),
                              (comic_root, 'comic', comics['books'])]:
        owned_new(root, 'pdf-v058-modes-' if kind == 'pdf' else 'comics-v058-modes-')
        marker = {
            'synthetic': True, 'realRequests': 0, 'cycles': 30, 'alternateModes': True,
            'workflowVersion': 2, 'cyclesPerBook': 15,
            'importCancelAfterBytes': 8 * 1024 * 1024,
            'continuousSteps': 24, 'continuousMinimumDistinctPages': 3,
            'zoomPanPerCycle': True,
            'entry': f'lib/{kind}_diagnostics_main.dart',
            'inputManifest': str(inputs / 'manifest.json'),
            'inputManifestSha256': digest(inputs / 'manifest.json'),
            'books': [{key: book[key] for key in ['path', 'pages', 'bytes', 'sha256']} |
                      {'name': f'v058-{kind}-{book["pages"]}'} for book in books],
        }
        if kind == 'pdf':
            marker['highlightStress'] = True
            marker['indexCancelAfterPages'] = 8
            marker['extraIndexCancellationOpenClosePairs'] = 2
        else:
            marker['modeSchedule'] = ['paged', 'scroll', 'spread']
        (root / f'{kind}-probe-input.json').write_text(json.dumps(marker, ensure_ascii=False, indent=2), encoding='utf-8')
        write = {
            'prepared': True, 'workloadExecuted': False, 'workflowVersion': 2,
            'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'entry': marker['entry'], 'reusedFixedInputs': args.reuse_inputs_r1,
            'inputManifest': marker['inputManifest'], 'inputManifestSha256': marker['inputManifestSha256'],
            'books': marker['books'], 'independentPdfAudit': audit,
            'sourceFilesWholeSha256Checked': True,
            'readerCycles': 30, 'readerCyclesPerBook': 15,
            'extraPdfIndexCancellationOpenClosePairs': 2 if kind == 'pdf' else 0,
            'plannedRawEvidence': ['empty actionable shelf', '8MiB partial copy then actual cancel SQL snapshots',
                'complete reimport matching unchanged source hashes', '30 actual zoom/pan/reset transforms',
                'two 24-step continuous reading segments with visible decoded pages',
                '30 disposed reader samples', 'actual closed SQLite SHA'],
            'limits': 'Preparation only. No App launch, native workflow, process memory result, physical gesture or FPS claim.',
        }
        (root / 'preparation-audit.json').write_text(json.dumps(write, ensure_ascii=False, indent=2), encoding='utf-8')
    print(json.dumps({'prepared': True, 'executed': False, 'reusedFixedInputs': args.reuse_inputs_r1, 'pdfInput': first,
                      'pdfRoot': str(pdf_root), 'comicRoot': str(comic_root)}, ensure_ascii=False))


if __name__ == '__main__':
    main()
