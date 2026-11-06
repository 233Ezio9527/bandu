"""Independent Pillow/ZIP scale inputs. Only writes a new, explicitly named directory.
Real image payloads are stored in ZIPs; these are not sparse/padding-only size tests.
"""
import argparse
import hashlib
import io
import json
import random
import zipfile
from pathlib import Path
from PIL import Image, ImageDraw

parser = argparse.ArgumentParser()
parser.add_argument('--output', required=True)
args = parser.parse_args()
root = Path(args.output).resolve()
root.mkdir(parents=True, exist_ok=False)
(root / 'synthetic-comics.json').write_text(json.dumps({'synthetic': True, 'realBooks': False}), encoding='utf-8')
manifest = {'synthetic': True, 'generator': 'Python Pillow + zipfile, stored JPEG images', 'books': []}
for name, count, width, height, quality in [('ordinary-1000', 1000, 960, 1440, 50), ('stress-10000', 10000, 640, 960, 50)]:
    payloads = []
    rng = random.Random(180017 + count)
    for n in range(8):
        image = Image.frombytes('RGB', (width, height), rng.randbytes(width * height * 3))
        draw = ImageDraw.Draw(image)
        draw.rectangle((0, 0, width, 180), fill=(30, 60, 90))
        draw.text((32, 45), f'BANDU SYNTHETIC {name} / pattern {n}', fill='white', font_size=28)
        stream = io.BytesIO(); image.save(stream, 'JPEG', quality=quality)
        payloads.append(stream.getvalue())
    path = root / f'{name}.cbz'
    expected = {}
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_STORED, allowZip64=True) as archive:
        for i in range(count):
            filename = f'pages/page{i+1}.jpg'
            data = payloads[i % len(payloads)]
            archive.writestr(filename, data)
            if i in [0, count // 2, count - 1]: expected[str(i)] = {'name': filename, 'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}
    digest = hashlib.sha256()
    with path.open('rb') as source:
        while chunk := source.read(1024 * 1024): digest.update(chunk)
    item = {'path': str(path), 'pages': count, 'width': width, 'height': height, 'bytes': path.stat().st_size,
            'sha256': digest.hexdigest(), 'samples': expected}
    manifest['books'].append(item)
    (root / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding='utf-8')
    print(f'{name}: {count} pages, {item["bytes"]:,} real encoded image bytes; SHA {item["sha256"]}', flush=True)
