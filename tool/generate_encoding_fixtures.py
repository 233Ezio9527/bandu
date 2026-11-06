"""Small independent codec oracles, using Python's codecs rather than Dart."""
from pathlib import Path
import json

root = Path(__file__).resolve().parent.parent / 'test' / 'fixtures' / 'encodings'
root.mkdir(parents=True, exist_ok=True)
unicode_text = '第一章 雨中的地图\n林舟说：“明天再走。”\nAstronaut 👩🏽‍🚀; cafe\u0301; ending。\n'
gbk_text = '第一章 雨中的地图\n林舟说：“明天再走。”\nChapter 1; English 123; 结束。\n'
cases = {
    'utf8': (unicode_text, 'utf-8-sig', b''),
    'utf16le': (unicode_text, 'utf-16-le', b'\xff\xfe'),
    'utf16be': (unicode_text, 'utf-16-be', b'\xfe\xff'),
    'utf16le-no-bom': (unicode_text, 'utf-16-le', b''),
    'utf16be-no-bom': (unicode_text, 'utf-16-be', b''),
    'gbk': (gbk_text, 'gbk', b''),
}
for name, (text, encoding, prefix) in cases.items():
    (root / f'{name}.txt').write_bytes(prefix + text.encode(encoding))
(root / 'expected.json').write_text(json.dumps({name: text for name, (text, _, _) in cases.items()}, ensure_ascii=False, indent=2), encoding='utf-8')
print(f'Generated {len(cases)} independent codec fixtures')
