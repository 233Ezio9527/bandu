"""Independent owned native-report audit; no user-library or network access."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

from pypdf import PdfReader

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = args.root.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('report-access-v036-')
result = json.loads((root / 'result.json').read_text(encoding='utf-8'))
assert result['version'] == '0.36.0' and result['schema'] == 21 and result['syntheticOnly']
assert result['realApiRequests'] == 0 and result['mockRequests'] == 3
assert all(result[key] for key in ('strictUnchanged', 'readRangesUnchanged',
                                  'ackRevokedOnScopeChange', 'reopenRequiresAcknowledgement'))
db = sqlite3.connect((root / 'reader.sqlite').as_uri() + '?mode=ro', uri=True)
try:
    assert db.execute('PRAGMA user_version').fetchone() == (21,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    assert db.execute('SELECT COUNT(*) FROM books').fetchone() == (1,)
    book, report = result['book'], result['report']
    text = ''.join(row[0] for row in db.execute('SELECT body FROM blocks WHERE book_id=? ORDER BY ordinal', (book,)))
    assert hashlib.sha256(text.encode('utf-8')).hexdigest() == result['sourceSha256Utf8']
    assert text == '银狐在桥边等待旅人。' * 5
    assert len(text.encode('utf-16-le')) // 2 == result['units']
    assert result['readLimit'] == result['units'] * 4 // 5
    config = json.loads(db.execute('SELECT config FROM companion_settings WHERE book_id=?', (book,)).fetchone()[0])
    assert config.get('strict', True) is True
    assert db.execute('SELECT COUNT(*) FROM read_ranges').fetchone() == (0,)
    assert db.execute('SELECT status,prepared FROM reports WHERE id=?', (report,)).fetchone() == ('complete', 1)
    nodes = db.execute('SELECT id,level,ordinal FROM report_nodes WHERE report_id=? ORDER BY level,ordinal', (report,)).fetchall()
    assert [row[0] for row in nodes] == result['nodes']
    assert [(row[1], row[2]) for row in nodes] == [(0, 0), (0, 1), (1, 0)]
    allowed = set()
    for node, _, _ in nodes:
        ranges = db.execute('''WITH RECURSIVE descendants(id) AS (
            SELECT ? UNION SELECT e.child_id FROM report_edges e JOIN descendants d ON d.id=e.parent_id)
            SELECT s.start,s.end FROM report_inputs i JOIN analysis_outputs o ON o.id=i.output_id
            JOIN analysis_segments s ON s.id=o.segment_id WHERE i.node_id IN (SELECT id FROM descendants)
            ORDER BY s.start''', (node,)).fetchall()
        assert ranges
        if all(0 <= start < end <= result['readLimit'] for start, end in ranges):
            allowed.add(node)
    assert allowed == {result['allowedNode']} == {nodes[0][0]}
    assert db.execute('SELECT COUNT(*) FROM analysis_outputs WHERE status=\'complete\'').fetchone() == (5,)
    assert db.execute('SELECT COUNT(*) FROM report_versions WHERE status=\'complete\'').fetchone() == (3,)
    assert db.execute('SELECT COUNT(*),SUM(reported_total) FROM ai_usage_attempts WHERE state=\'complete\'').fetchone() == (3, 57)
finally:
    db.close()

paths = {'1.txt': root / 'originals/1.txt',
         'report-snapshot.jsonl': root / 'export/report-snapshot.jsonl',
         'complete-report.md': root / 'complete-report.md',
         'complete-report.pdf': root / 'complete-report.pdf'}
assert set(paths) == set(result['files'])
for name, path in paths.items():
    assert hashlib.sha256(path.read_bytes()).hexdigest() == result['files'][name]
assert paths['1.txt'].read_text(encoding='utf-8') == text
records = [json.loads(line) for line in paths['report-snapshot.jsonl'].read_text(encoding='utf-8').splitlines()]
assert records[0]['spoilers'] is True and records[0]['details'] is True
assert {row['node'] for row in records[1:]} == set(result['nodes'])
assert '可能包含当前阅读范围外' in paths['complete-report.md'].read_text(encoding='utf-8')
pdf = PdfReader(paths['complete-report.pdf'])
pdf_text = '\n'.join(page.extract_text() or '' for page in pdf.pages)
assert pdf.pages and '含后文资料' in pdf_text and '深度拆书报告' in pdf_text
images = {}
for name in ('scoped-report', 'complete-report', 'revoked-report'):
    data = (root / f'{name}.png').read_bytes()
    assert data.startswith(b'\x89PNG\r\n\x1a\n') and len(data) > 1000
    images[f'{name}.png'] = hashlib.sha256(data).hexdigest()
audit = {'verified': True, 'root': str(root), 'schema': 21,
         'allowedNodes': sorted(allowed), 'allNodes': result['nodes'],
         'strictUnchanged': True, 'readRangesUnchanged': True,
         'completeSpoilerExportVerified': True, 'pdfPages': len(pdf.pages),
         'mockRequests': 3, 'realApiRequests': 0, 'images': images,
         'visualReviewRequired': True}
args.output.write_text(json.dumps(audit, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(audit, ensure_ascii=False))
