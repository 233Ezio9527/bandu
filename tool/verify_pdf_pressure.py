"""Independent pypdf checks; read selected image streams, never entire books."""
import hashlib
import json
from pathlib import Path
import zipfile
from pypdf import PdfReader

root = Path('D:/codex-toolchains/benchmarks/pdf-v019-full')
manifest = json.loads((root / 'manifest.json').read_text(encoding='utf-8'))
assert manifest['synthetic']
checked = []
for book in manifest['books']:
    with Path(book['path']).open('rb') as stream, zipfile.ZipFile(book['source']) as source:
        pdf = PdfReader(stream, strict=True)
        assert len(pdf.pages) == book['pages']
        for n in [0, book['pages'] // 2, book['pages'] - 1]:
            page = pdf.pages[n]
            text = page.extract_text()
            assert f'PDF PRESSURE SOURCE PAGE {n + 1} OF {book["pages"]}' in text
            assert f'Page {n + 1} line 12:' in text
            jpeg = page['/Resources']['/XObject']['/Im0'].get_data()
            assert hashlib.sha256(jpeg).digest() == hashlib.sha256(source.read(f'pages/page{n + 1}.jpg')).digest()
            assert len(jpeg) > 100000
            checked.append({'pages': book['pages'], 'ordinal': n, 'textLength': len(text), 'jpegBytes': len(jpeg)})
(root / 'independent-audit.json').write_text(json.dumps({'verified': True, 'reader': 'pypdf', 'samples': checked}, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'samples': len(checked)}))
