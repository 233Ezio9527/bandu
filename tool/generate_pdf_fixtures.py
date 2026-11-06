"""Owned mixed PDF for text/geometry tests. No real book or network input."""
import hashlib
import io
import json
from pathlib import Path

from PIL import Image, ImageDraw
from pypdf import PdfReader
from reportlab.lib.pagesizes import A4, landscape
from reportlab.lib.utils import ImageReader
from reportlab.pdfbase import pdfmetrics, ttfonts
from reportlab.pdfgen.canvas import Canvas

root = Path(__file__).resolve().parent.parent
output = root / 'test' / 'fixtures' / 'pdf' / 'mixed.pdf'
output.parent.mkdir(parents=True, exist_ok=True)
if output.exists():
    raise FileExistsError('Keep the existing independently verified fixture; use an explicitly reviewed update.')
fonts = Path('C:/Windows/Fonts')
pdfmetrics.registerFont(ttfonts.TTFont('FixtureCjk', str(fonts / 'simhei.ttf')))
pdfmetrics.registerFont(ttfonts.TTFont('FixtureSymbols', str(fonts / 'seguisym.ttf')))

# ReportLab's stock formatter emits five hex digits for supplementary Unicode,
# which is not a UTF-16BE ToUnicode destination. Only this fixture authoring
# process corrects those mappings; no reader library is modified here.
original_cmap = ttfonts.makeToUnicodeCMap
def cmap(fontname, subset):
    result = original_cmap(fontname, subset)
    for index, value in enumerate(subset):
        if value > 0xffff:
            result = result.replace(f'<{index:02X}> <{value:04X}>',
                                    f'<{index:02X}> <{chr(value).encode("utf-16-be").hex().upper()}>')
    return result
ttfonts.makeToUnicodeCMap = cmap

canvas = Canvas(str(output), pagesize=A4, pageCompression=1, invariant=1)
canvas.setTitle('Bandu synthetic PDF geometry and text fixture')
canvas.setAuthor('Bandu automated tests')

def line(text, x, y, size=14, font='Helvetica'):
    canvas.setFont(font, size); canvas.drawString(x, y, text)

line('PDF text layer - page 1', 48, 790, 24)
line('LARGE HEADING', 48, 740, 28)
line('Small printed note with a different type size.', 48, 705, 10)
line('林舟在旧书里发现了一张地图。小狐狸仍在窗边等候。', 48, 660, 16, 'FixtureCjk')
for n in range(12):
    line(f'Visible passage {n + 1:02d}: a friend waits beside the stone bridge.', 48, 610 - n * 32, 13)
line('PAGE_ONE_END', 48, 95, 12); canvas.showPage()

line('Unread continuation - page 2', 48, 790, 22)
line('UNREAD_SECRET_SILVER_FOX_314159', 48, 730, 14)
line('This marker is for strict-scope tests, not an external fact.', 48, 695, 12)
canvas.showPage()

canvas.setPageSize(landscape(A4))
line('Two columns - page 3', 48, 550, 22)
for n in range(8):
    line(f'LEFT {n+1}: bridge, rain and map.', 48, 495 - n * 35, 12)
for n in range(8):
    line(f'RIGHT {n+1}: forest, fox and stars.', 445, 495 - n * 35, 12)
canvas.showPage()

canvas.setPageSize(A4); canvas.setPageRotation(90)
line('Rotated page 4 - selection geometry', 48, 530, 18)
line('ROTATION_MARKER_90', 48, 470, 14); canvas.showPage()
canvas.setPageRotation(0); canvas.setPageSize(A4)

image = Image.new('RGB', (1000, 1300), '#e8eee8')
draw = ImageDraw.Draw(image)
draw.rectangle((40, 40, 960, 1260), outline='#376756', width=8)
draw.text((90, 190), 'SCANNED PAGE - IMAGE ONLY', fill='#1c3028', font_size=38)
draw.text((90, 340), 'RASTER_SECRET_NO_OCR_271828', fill='#1c3028', font_size=32)
pixels = io.BytesIO(); image.save(pixels, 'PNG'); payload = pixels.getvalue()
canvas.drawImage(ImageReader(io.BytesIO(payload)), 30, 35, width=535, height=745)
canvas.showPage()

line('Mixed page 6: this line has a text layer.', 48, 790, 18)
line('MIXED_VECTOR_TEXT_ONLY', 48, 745, 14)
canvas.drawImage(ImageReader(io.BytesIO(payload)), 80, 95, width=430, height=570)
canvas.showPage()

canvas.setPageSize((420, 1800))
line('Tall page 7 - TOP_VISIBLE', 30, 1740, 18)
for n in range(14): line(f'Long page segment {n+1:02d}', 30, 1640 - n * 100, 14)
line('TALL_BOTTOM_UNREAD_SECRET', 30, 70, 14); canvas.showPage()

canvas.setPageSize(A4)
line('Supplementary Unicode - page 8', 48, 790, 20)
supplementary = 'START A💡B😀C𝄞D END'
line(supplementary, 48, 710, 26, 'FixtureSymbols')
line('AFTER_SUPPLEMENTARY_MARKER', 48, 650, 14)
canvas.showPage(); canvas.save()

reader = PdfReader(output)
texts = [page.extract_text() or '' for page in reader.pages]
assert len(texts) == 8
assert '林舟' in texts[0] and 'PAGE_ONE_END' in texts[0]
assert 'UNREAD_SECRET_SILVER_FOX_314159' in texts[1]
assert texts[4].strip() == ''
assert 'MIXED_VECTOR_TEXT_ONLY' in texts[5] and 'RASTER_SECRET_NO_OCR_271828' not in texts[5]
assert supplementary in texts[7], repr(texts[7])
metadata = {'synthetic': True, 'pages': 8, 'scannedPage': 5, 'mixedPage': 6,
            'supplementaryText': supplementary, 'supplementaryUtf16Units': len(supplementary.encode('utf-16-le')) // 2,
            'textByPage': texts, 'sha256': hashlib.sha256(output.read_bytes()).hexdigest(),
            'fonts': 'Embedded subsets of locally installed SimHei/Segoe UI Symbol; no external font dependency in PDF',
            'authoring': 'ReportLab; independent pypdf extraction and Poppler rendering required'}
(output.parent / 'expected.json').write_text(json.dumps(metadata, ensure_ascii=False, indent=2), encoding='utf-8')
print(f'Created synthetic 8-page PDF, SHA {metadata["sha256"]}, {output.stat().st_size:,} bytes')
