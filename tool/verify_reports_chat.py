"""Independent audit of the owned v026 native fixture, archive and PDF text."""
import argparse
import hashlib
import json
from pathlib import Path
import sqlite3
import struct
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('root', type=Path)
args = parser.parse_args()
root = args.root.resolve()
assert root.name.startswith('reports-chat-v026-')
evidence = json.loads((root / 'evidence.json').read_text(encoding='utf-8'))
assert evidence['schema'] == 18 and evidence['realApiCalls'] == 0
source = (root / 'originals/book.txt').read_bytes()
assert hashlib.sha256(source).hexdigest() == evidence['sourceHash']
canonical_utf16 = source.decode('utf-8').encode('utf-16-le')
assert len(canonical_utf16) // 2 == evidence['sourceUnits']


def header(stream):
    count = struct.unpack('<I', stream.read(4))[0]
    assert 2 <= count <= 8192
    return json.loads(stream.read(count))


def audit(db):
    assert db.execute('PRAGMA user_version').fetchone() == (18,)
    assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    assert ''.join(r[0] for r in db.execute('SELECT body FROM blocks ORDER BY ordinal')).encode('utf-8') == source
    outputs = {}
    for identifier, encoded, state, content, summary in db.execute('SELECT id,source_json,status,content,summary FROM analysis_outputs'):
        assert state == 'complete'
        proof = json.loads(encoded)
        assert proof['bookId'] == evidence['bookId'] and proof['hidden'] == []
        assert canonical_utf16[proof['start']*2:proof['end']*2].decode('utf-16-le') == proof['text']
        assert json.loads(content)['summary'] == summary
        outputs[identifier] = proof
    rid = evidence['reportId']
    assert db.execute('SELECT status,prepared FROM reports WHERE id=?', (rid,)).fetchone() == ('complete', 1)
    nodes = dict((r[0], (r[1], r[2])) for r in db.execute('SELECT id,level,status FROM report_nodes WHERE report_id=?', (rid,)))
    assert len(nodes) == 3 and all(v[1] == 'complete' for v in nodes.values())
    assert sorted(v[0] for v in nodes.values()) == [0, 0, 1]
    report_inputs = list(db.execute('SELECT node_id,ordinal,output_id FROM report_inputs ORDER BY node_id,ordinal'))
    assert len(report_inputs) == 5
    for node, ordinal, identifier in report_inputs:
        assert nodes[node][0] == 0 and 0 <= ordinal < 4
        assert outputs[identifier]['end'] <= evidence['readSeedEnd']
    for parent, ordinal, child in db.execute('SELECT parent_id,ordinal,child_id FROM report_edges'):
        assert nodes[parent][0] == nodes[child][0] + 1 and 0 <= ordinal < 4
    versions = list(db.execute('SELECT node_id,status,parsed_json,content,usage FROM report_versions'))
    assert len(versions) == 3
    for node, state, parsed, content, usage in versions:
        assert state == 'complete' and usage == 31
        structured = json.loads(parsed)
        assert structured == json.loads(content)
        count = db.execute('SELECT COUNT(*) FROM '+('report_inputs WHERE node_id=?' if nodes[node][0] == 0 else 'report_edges WHERE parent_id=?'), (node,)).fetchone()[0]
        assert 1 <= count <= 4
        for section in structured['sections']:
            assert section['refs'] and all(1 <= ref <= count for ref in section['refs'])
            assert type(section['inferred']) is bool
        assert '终幕秘密' not in content
    answers = {}
    for identifier, reply_to, question, context, model in db.execute('SELECT id,reply_to,question,context,profile FROM ai_explanations'):
        context = json.loads(context)
        assert context['wholeBookChat'] is True and json.loads(model)['model'] == 'native-chat'
        refs = context['recallSources']
        assert context['materials']
        for material in context['materials']:
            proof = outputs[material['id']]
            ref = refs[material['ref']]
            assert (ref['a'], ref['z'], ref['t']) == (proof['start'], proof['end'], proof['text'])
            assert ref['z'] <= evidence['readSeedEnd']
        answers[identifier] = (reply_to, question, context)
    assert len(answers) == 2
    assert answers[evidence['answerId']][0] is None
    reply = answers[evidence['replyId']]
    assert reply[0] == evidence['answerId'] and evidence['answerId'] in reply[2]['ids']
    usage = list(db.execute('SELECT task,model,reported_total,state,report_id FROM ai_usage_attempts ORDER BY id'))
    expected = {'analysis': evidence['analysisCalls'], 'deepReport': 3, 'wholeBookChat': 2}
    assert {k: sum(r[0] == k for r in usage) for k in expected} == expected
    assert all(r[2:4] == (31, 'complete') for r in usage)
    assert all(r[4] == rid for r in usage if r[0] == 'deepReport')
    assert len(usage) == len(evidence['mockCalls'])
    assert not db.execute('SELECT 1 FROM read_ranges WHERE end>?', (evidence['sourceUnits']-4,)).fetchall()
    return len(usage)


with tempfile.TemporaryDirectory(prefix='report-audit-', dir=root) as work:
    snapshot = Path(work) / 'snapshot.sqlite'
    archive = Path(evidence['backup'])
    # Windows build-drive aliases are removed after the native run.
    if not archive.exists():
        archive = next((root / 'backup').glob('*.bandu'))
    records = {}
    with archive.open('rb') as stream:
        assert stream.read(8) == b'BANDU01\n'
        meta = header(stream)
        assert meta['schema'] == 18 and meta['secrets'] is False and meta['books'] == 1
        while True:
            entry = header(stream)
            if 'end' in entry:
                assert entry['end'] == len(records) == 2 and not stream.read(1)
                break
            name, remaining = entry['name'], entry['length']
            assert name not in records and name in ('reader.sqlite', 'originals/1.txt')
            digest = hashlib.sha256()
            target = snapshot.open('xb') if name == 'reader.sqlite' else None
            try:
                while remaining:
                    chunk = stream.read(min(65536, remaining))
                    assert chunk
                    digest.update(chunk)
                    remaining -= len(chunk)
                    if target:
                        target.write(chunk)
            finally:
                if target:
                    target.close()
            assert digest.hexdigest() == entry['sha256']
            if name.endswith('.txt'):
                assert digest.hexdigest() == evidence['sourceHash']
            records[name] = entry
    restored = next((root / 'restored-libraries').glob('restore-*/reader.sqlite'))
    databases = [sqlite3.connect(file.as_uri()+'?mode=ro', uri=True) for file in (root / 'reader.sqlite', snapshot, restored)]
    compared = 0
    try:
        for db in databases:
            requests = audit(db)
        left, right = databases[1:]
        for table, in left.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"):
            if table in ('books', 'chapter_undo_meta', 'pdf_documents', 'file_cleanup'):
                continue
            escaped = table.replace('"', '""')
            columns = len(left.execute(f'PRAGMA table_info("{escaped}")').fetchall())
            order = ','.join(str(i) for i in range(1, columns+1))
            assert left.execute(f'SELECT * FROM "{escaped}" ORDER BY {order}').fetchall() == right.execute(f'SELECT * FROM "{escaped}" ORDER BY {order}').fetchall(), table
            compared += 1
    finally:
        for db in databases:
            db.close()

for call in evidence['mockCalls']:
    if call['model'] != 'native-analysis':
        assert '终幕秘密' not in json.dumps(call, ensure_ascii=False)
markdown = (root / 'exports/deep-report.md').read_text(encoding='utf-8')
assert '人物' in markdown and '终幕秘密' not in markdown
result = {'verified': True, 'schema': 18, 'realApiRequests': 0, 'mockRequests': requests,
          'hierarchicalReportNodes': 3, 'scopedMaterialInputs': 5, 'chatTurns': 2,
          'reportedTokens': requests*31, 'rawTablesCompared': compared,
          'sourceSha256': evidence['sourceHash'], 'unreadTailPreserved': True,
          'archiveAndRestoreVerified': True}
(root / 'audit.json').write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps(result, ensure_ascii=False))
