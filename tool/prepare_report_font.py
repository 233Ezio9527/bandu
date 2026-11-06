"""Reproducible, pinned OFL font preparation; not an application dependency."""
import argparse
import hashlib
import json
from pathlib import Path

from fontTools import __version__
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

parser = argparse.ArgumentParser()
parser.add_argument('--source', type=Path, required=True)
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
source = args.source.read_bytes()
source_hash = hashlib.sha256(source).hexdigest()
assert source_hash == 'd68bafcb48a2707749396aa12bbbd833cb70401f3a9a689fd2902c7e0d295964'
blob = hashlib.sha1(b'blob ' + str(len(source)).encode() + b'\0' + source).hexdigest()
assert blob == '5371a543be5fc670c7cdee9760c03554ee3e9b8e'
destination = root / 'assets/fonts/BanduReportSC-Regular.ttf'
assert not destination.exists(), 'Do not overwrite an existing font silently'
license_file = root / 'assets/fonts/OFL-NotoSansSC.txt'
assert 'SIL OPEN FONT LICENSE Version 1.1' in license_file.read_text(encoding='utf-8')
font = TTFont(args.source, recalcTimestamp=False)
copyright_notice = font['name'].getDebugName(0)
created, modified = font['head'].created, font['head'].modified
instantiateVariableFont(font, {'wght': 400}, inplace=True)
names = {1: 'Bandu Report SC', 2: 'Regular', 3: 'BanduReportSC-Regular-2.004',
         4: 'Bandu Report SC Regular', 6: 'BanduReportSC-Regular',
         16: 'Bandu Report SC', 17: 'Regular'}
for item in font['name'].names:
    if item.nameID in names:
        item.string = names[item.nameID].encode(item.getEncoding())
font['OS/2'].usWeightClass = 400
font['OS/2'].fsSelection = (font['OS/2'].fsSelection | 64) & ~33
font['head'].macStyle &= ~3
font['head'].created, font['head'].modified = created, modified
font.save(destination)
font.close()
check = TTFont(destination, lazy=True)
assert 'fvar' not in check and check['OS/2'].usWeightClass == 400
assert check['name'].getDebugName(1) == 'Bandu Report SC'
mapping = check.getBestCmap()
assert all(ord(c) in mapping for c in '伴读小说深度拆书报告情节人物关系世界观种族伏笔语言文风原文推测')
metadata = {
    'source': 'https://raw.githubusercontent.com/notofonts/noto-cjk/165c01b46ea533872e002e0785ff17e44f6d97d8/Sans/Variable/TTF/Subset/NotoSansSC-VF.ttf',
    'sourceCommit': '165c01b46ea533872e002e0785ff17e44f6d97d8',
    'sourceSha256': source_hash, 'sourceGitBlobSha1': blob,
    'license': 'SIL Open Font License 1.1', 'copyright': copyright_notice,
    'modification': 'Static weight 400; renamed family Bandu Report SC; original cmap retained',
    'fontTools': __version__, 'codepoints': len(mapping),
    'bytes': destination.stat().st_size,
    'sha256': hashlib.sha256(destination.read_bytes()).hexdigest(),
}
check.close()
(root / 'assets/fonts/REPORT-FONT.json').write_text(json.dumps(metadata, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(metadata, ensure_ascii=False))
