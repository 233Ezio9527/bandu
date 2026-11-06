"""Write real JPEG-backed PDFs without whole-book buffers or padding.

Inputs are our independently generated comic fixtures. Every source image has
its own PDF stream; repeated patterns deliberately remain separate objects.
Text is vector text, so rendering, indexing and text-cache eviction all run.
"""
import argparse
import hashlib
import json
from pathlib import Path
import zipfile


def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            result.update(chunk)
    return result.hexdigest()


def write_pdf(source, target, pages, width, height):
    target.parent.mkdir(parents=True, exist_ok=True)
    offsets = [0] * (4 + pages * 3)
    with zipfile.ZipFile(source) as archive, target.open('wb') as out:
        def obj(number, body):
            offsets[number] = out.tell()
            out.write(f'{number} 0 obj\n'.encode('ascii'))
            out.write(body)
            out.write(b'\nendobj\n')

        def stream_obj(number, dictionary, data):
            obj(number, dictionary + f' /Length {len(data)} >>\nstream\n'.encode('ascii') + data + b'\nendstream')

        out.write(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n')
        obj(1, b'<< /Type /Catalog /Pages 2 0 R >>')
        kids = ' '.join(f'{4 + i * 3} 0 R' for i in range(pages))
        obj(2, f'<< /Type /Pages /Count {pages} /Kids [{kids}] >>'.encode('ascii'))
        obj(3, b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>')
        for i in range(pages):
            page, content, image = 4 + i * 3, 5 + i * 3, 6 + i * 3
            payload = archive.read(f'pages/page{i + 1}.jpg')
            stream_obj(image, f'<< /Type /XObject /Subtype /Image /Width {width} /Height {height} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode'.encode('ascii'), payload)
            lines = [f'PDF PRESSURE SOURCE PAGE {i + 1} OF {pages}'] + [
                f'Page {i + 1} line {n:02}: The fox remembers the bridge, the river and the stars. Selection keeps exact source offsets.'
                for n in range(1, 13)
            ]
            text = 'BT /F1 8 Tf 9 TL 18 826 Td\n' + '\n'.join(f'({line}) Tj T*' for line in lines) + '\nET\n'
            draw = b'q 440 0 0 660 77 20 cm /Im0 Do Q\n' + text.encode('ascii')
            stream_obj(content, b'<<', draw)
            obj(page, f'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 3 0 R >> /XObject << /Im0 {image} 0 R >> >> /Contents {content} 0 R >>'.encode('ascii'))
        xref = out.tell()
        out.write(f'xref\n0 {len(offsets)}\n0000000000 65535 f \n'.encode('ascii'))
        for offset in offsets[1:]:
            out.write(f'{offset:010d} 00000 n \n'.encode('ascii'))
        out.write(f'trailer\n<< /Size {len(offsets)} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n'.encode('ascii'))
    return {'path': str(target), 'pages': pages, 'bytes': target.stat().st_size, 'sha256': digest(target), 'source': str(source), 'jpegWidth': width, 'jpegHeight': height}


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--comics', default='D:/codex-toolchains/benchmarks/comics-v018-full/manifest.json')
    parser.add_argument('--output', default='D:/codex-toolchains/benchmarks/pdf-v019-full')
    args = parser.parse_args()
    inputs = json.loads(Path(args.comics).read_text(encoding='utf-8'))['books']
    books = []
    for source in inputs:
        target = Path(args.output) / f'pressure-{source["pages"]}.pdf'
        books.append(write_pdf(Path(source['path']), target, source['pages'], source['width'], source['height']))
        print(json.dumps(books[-1]), flush=True)
    (Path(args.output) / 'manifest.json').write_text(json.dumps({'synthetic': True, 'generator': 'Owned streaming PDF writer, actual vector text and JPEG streams, no padding', 'books': books}, indent=2), encoding='utf-8')
