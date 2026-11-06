"""Independent check for the owned synthetic report-memory export."""
import argparse
import hashlib
import json
from pathlib import Path
import re

from pypdf import PdfReader

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith(('bandu-full-v028-', 'bandu-full-v029-', 'bandu-full-v030-', 'bandu-full-v031-', 'bandu-full-v032-', 'bandu-full-v033-', 'bandu-full-v034-', 'bandu-full-v035-', 'bandu-full-v036-', 'bandu-full-v037-', 'bandu-full-v038-', 'bandu-full-v039-', 'bandu-full-v040-', 'bandu-full-v041-', 'bandu-full-v043-', 'bandu-full-v044-'))
folder = root / 'report-export'
pdf = folder / 'memory-report.pdf'
snapshot = [json.loads(line) for line in (folder / 'report-snapshot.jsonl').read_text(encoding='utf-8').splitlines()]
sections = [s for row in snapshot[1:] for s in row['sections']]
reader = PdfReader(pdf)
text = ''
for page in reader.pages:
    lines = page.extract_text().splitlines()
    assert lines[0] == '伴读 / ' + snapshot[0]['book']
    assert lines[1].startswith('按所选阅读范围生成 第 ')
    text += ''.join(lines[2:])
    for font_ref in page['/Resources']['/Font'].values():
        font = font_ref.get_object()
        assert '/ToUnicode' in font
        descendant = font['/DescendantFonts'][0].get_object()
        descriptor = descendant['/FontDescriptor']
        assert len(descriptor['/FontFile2'].get_data()) > 1000
compact = re.sub(r'\s+', '', text)
sentence = '这些文字仅用于检查报告布局、中文字体加载、流式文件输出及后台线程释放。'
expected = sum(s['body'].count(sentence) for s in sections)
assert expected == 90 and compact.count(sentence) == expected
assert all(re.sub(r'\s+', '', s['heading']) in compact for s in sections)
assert len(reader.pages) == 3 and '�' not in text
with pdf.open('rb') as stream:
    digest = hashlib.file_digest(stream, 'sha256').hexdigest()
result = {'verified': True, 'pages': len(reader.pages), 'bytes': pdf.stat().st_size,
          'sha256': digest, 'completeRepeatedParagraphs': expected,
          'repeatedPageHeadersRemoved': len(reader.pages),
          'embeddedUnicodeFontVerified': True, 'syntheticOnly': True,
          'visualReviewRecordedSeparately': True}
assert not args.output.exists()
args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result))
