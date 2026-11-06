"""Preserve original page blocks plus latest known block amendments from history.

The original create call did not retain server-assigned block IDs, so this is
an evidence corpus, not a claim that all edits have been replayed into a page.
"""
import argparse
import hashlib
import json
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('history', type=Path)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
raw = args.history.read_bytes()
turns = json.loads(raw.decode('utf-8-sig'))
latest = {}
initial = []
insertions = []
architecture = []
title = None
page_id = 'page_62a5ecc772808191b524f6ca6ff4dfc4'
for turn, entry in enumerate(turns):
    for mutation in entry['pageMutations']:
        tool, params = mutation['tool'], mutation['arguments']
        if tool.endswith('create_page'):
            if params['title'] == '伴读阅读器第一版完整产品需求稿与审查':
                initial = params['initial_blocks']
            elif params['title'] == '伴读阅读器双端架构与低内存验证方案':
                architecture = params['initial_blocks']
        elif tool.endswith('edit_page') and params.get('page_id') == page_id:
            for operation in params.get('operations', []):
                if operation['op'] == 'replace_block_markdown':
                    latest[operation['block_id']] = {
                        'turn': turn, 'markdown': operation['markdown'],
                        'expectedPreviousHash': operation['expected_hash'],
                    }
                elif operation['op'] == 'insert_markdown':
                    insertions.append({'turn': turn, 'operation': operation})
                elif operation['op'] == 'set_title':
                    title = operation['title']
assert initial and architecture and title == '伴读阅读器第一版产品需求定稿'
assert len(latest) == 78
result = {
    'source': str(args.history), 'sourceSha256': hashlib.sha256(raw).hexdigest(),
    'title': title, 'pageId': page_id, 'initialBlocks': initial,
    'latestAmendmentsByBlockId': latest, 'insertions': insertions,
    'architectureInitialBlocks': architecture,
    'limits': 'Historical evidence corpus. Initial strings contain multiple server blocks; IDs were not preserved. Do not treat this as a fully replayed final page or discard later amendments.',
}
assert not args.output.exists(), 'Never overwrite approved-history evidence'
args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'initialBlocks': len(initial), 'latestAmendments': len(latest), 'architectureBlocks': len(architecture)}))
