"""Create owned text/EPUB inputs; no downloaded books or API calls."""
import argparse
import hashlib
import json
import zipfile
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('output', type=Path)
args = parser.parse_args()
root = args.output.resolve()
root.mkdir(parents=True, exist_ok=True)
intro = '第一章 石桥\n\n银狐走过石桥。\n\n林舟打开地图。\n\n'
line = '银狐沿河前行，林舟在树下读信。\n\n'
target = 20000000
with (root / 'novel.txt').open('w', encoding='utf-8', newline='') as stream:
    stream.write(intro)
    remaining = target - len(intro)
    chunk = line * 1000
    while remaining >= len(chunk):
        stream.write(chunk)
        remaining -= len(chunk)
    stream.write(('尾' * remaining))
(root / 'report.md').write_text('# 第一章 石桥\n\n**银狐**走过石桥。\n\n林舟打开地图。\n\n' + line * 500, encoding='utf-8')
with zipfile.ZipFile(root / 'novel.epub', 'w', zipfile.ZIP_DEFLATED) as archive:
    archive.writestr('mimetype', 'application/epub+zip', compress_type=zipfile.ZIP_STORED)
    archive.writestr('META-INF/container.xml', '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
    archive.writestr('OEBPS/content.opf', '<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">bandu-owned-v022</dc:identifier><dc:title>划线原生验证</dc:title><dc:language>zh</dc:language></metadata><manifest><item id="one" href="one.xhtml" media-type="application/xhtml+xml"/><item id="two" href="two.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="one"/><itemref idref="two"/></spine></package>')
    for name, body in [('one', '<h1 style="font-size:1.7em;text-align:center">第一章 石桥</h1><p>银狐走过石桥。</p><p>林舟打开地图。</p>' + '<p>河岸上有一只小狐狸。</p>' * 400), ('two', '<h2>第二章 未读</h2><p>后面的内容不因划线变成已读。</p>' * 500)]:
        archive.writestr('OEBPS/' + name + '.xhtml', '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>原生验证</title></head><body>' + body + '</body></html>')
manifest = {'synthetic': True, 'realRequests': 0, 'txtUtf16Units': target, 'files': []}
for path in sorted(root.iterdir()):
    if path.name == 'manifest.json':
        continue
    h = hashlib.sha256()
    with path.open('rb') as stream:
        while data := stream.read(1024 * 1024):
            h.update(data)
    manifest['files'].append({'name': path.name, 'bytes': path.stat().st_size, 'sha256': h.hexdigest()})
(root / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(manifest, ensure_ascii=False))
