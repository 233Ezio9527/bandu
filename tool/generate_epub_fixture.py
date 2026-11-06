"""Stream generated, original EPUB fixtures and independent canonical hashes."""
import argparse
import hashlib
import json
import pathlib
import zipfile

parser = argparse.ArgumentParser()
parser.add_argument('output', type=pathlib.Path)
parser.add_argument('--chapters', type=int, default=1)
parser.add_argument('--units', type=int, default=20_000_000)
args = parser.parse_args()
args.output.parent.mkdir(parents=True, exist_ok=True)
paragraph = '清晨林舟沿着河岸找到地图，小狐狸一直跟在身后。😀'
paragraph_units = len(paragraph.encode('utf-16-le')) // 2
repeats = max(1, args.units // args.chapters // paragraph_units)
digest = hashlib.sha256()
units = 0


def canonical(text):
    global units
    digest.update(text.encode('utf-8'))
    units += len(text.encode('utf-16-le')) // 2


with zipfile.ZipFile(args.output, 'w', compression=zipfile.ZIP_DEFLATED) as book:
    book.writestr('mimetype', 'application/epub+zip', compress_type=zipfile.ZIP_STORED)
    book.writestr('META-INF/container.xml',
                  '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
                  '<rootfiles><rootfile full-path="OEBPS/book.opf"/></rootfiles></container>')
    with book.open('OEBPS/book.opf', 'w') as package:
        package.write(b'<package xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest>')
        for i in range(args.chapters):
            package.write(f'<item id="c{i}" href="chapter-{i}.xhtml" '
                          'media-type="application/xhtml+xml"/>'.encode())
        package.write(b'</manifest><spine>')
        for i in range(args.chapters):
            package.write(f'<itemref idref="c{i}"/>'.encode())
        package.write(b'</spine></package>')
    for i in range(args.chapters):
        title = f'第{i + 1}章'
        with book.open(f'OEBPS/chapter-{i}.xhtml', 'w') as chapter:
            chapter.write(('<html xmlns="http://www.w3.org/1999/xhtml"><head><title>fixture</title>'
                           '</head><body><h1>' + title + '</h1><p>').encode())
            canonical(title + '\n\n')
            written = 0
            while written < repeats:
                count = min(1000, repeats - written)
                text = paragraph * count
                chapter.write(text.encode())
                canonical(text)
                written += count
            chapter.write(b'</p></body></html>')
            canonical('\n\n')
report = {'file': str(args.output), 'chapters': args.chapters,
          'canonicalUtf16Units': units, 'canonicalSha256Utf8': digest.hexdigest(),
          'zipBytes': args.output.stat().st_size}
args.output.with_suffix('.expected.json').write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(report, ensure_ascii=False))
