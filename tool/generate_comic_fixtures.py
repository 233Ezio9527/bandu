"""Generate owned, independent ZIP/Pillow fixtures; these small files are not a scale benchmark."""
from pathlib import Path
from PIL import Image, ImageDraw
import io
import json
import hashlib
import struct
import zipfile

root = Path(__file__).resolve().parent.parent / 'test' / 'fixtures' / 'comics'
root.mkdir(parents=True, exist_ok=True)
images = {}
for n in (1, 2, 10):
    image = Image.new('RGB', (320, 480), (40 + n * 10, 120, 170))
    draw = ImageDraw.Draw(image)
    draw.text((35, 40), f'PAGE {n}', fill='white', font_size=35)
    draw.rectangle((25, 120, 295, 435), outline='white', width=4)
    stream = io.BytesIO()
    image.save(stream, format='PNG')
    images[f'volume 1/page{n}.png'] = stream.getvalue()
    (root / f'page{n}.png').write_bytes(stream.getvalue())
expected = {name: hashlib.sha256(data).hexdigest() for name, data in images.items()}
with zipfile.ZipFile(root / 'natural.cbz', 'w') as archive:
    archive.writestr('volume 1/page10.png', images['volume 1/page10.png'], compress_type=zipfile.ZIP_DEFLATED)
    archive.writestr('volume 1/page2.png', images['volume 1/page2.png'], compress_type=zipfile.ZIP_STORED)
    archive.writestr('volume 1/page1.png', images['volume 1/page1.png'], compress_type=zipfile.ZIP_DEFLATED)
    archive.writestr('__MACOSX/._page0.png', b'ignored')
    archive.writestr('README.txt', b'Not a page')
with zipfile.ZipFile(root / 'forced64.cbz', 'w') as archive:
    with archive.open('page1.png', 'w', force_zip64=True) as entry:
        entry.write(images['volume 1/page1.png'])
with zipfile.ZipFile(root / 'traversal.cbz', 'w') as archive:
    archive.writestr('../page1.png', images['volume 1/page1.png'])
with zipfile.ZipFile(root / 'duplicates.cbz', 'w') as archive:
    archive.writestr('page1.png', b'first')
    archive.writestr('page1.png', b'second')
with zipfile.ZipFile(root / 'no-images.zip', 'w') as archive:
    archive.writestr('notes.txt', b'hello')
data = bytearray((root / 'natural.cbz').read_bytes())
eocd = data.rfind(b'PK\x05\x06')
struct.pack_into('<HH', data, eocd + 8, 1, 1)
(root / 'false-count.cbz').write_bytes(data)
data = bytearray((root / 'natural.cbz').read_bytes())
central = data.find(b'PK\x01\x02')
struct.pack_into('<I', data, central + 16, 12345)
(root / 'bad-crc.cbz').write_bytes(data)
(root / 'expected.json').write_text(json.dumps(expected, indent=2), encoding='utf-8')
print('Generated comic fixtures (ordinary/ZIP64/unsafe/duplicate/bad CRC/false count)')
