"""Read-only dependency inventory for the next maintenance stage; no user data."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import re
import sqlite3

p = argparse.ArgumentParser()
p.add_argument('--library', type=Path, required=True)
p.add_argument('--output', type=Path, required=True)
a = p.parse_args()
root = a.library.resolve()
assert root.drive.upper() == 'D:' and root.name.startswith('bandu-full-v055-contexts')
marker = json.loads((root / 'memory-probe-input.json').read_text(encoding='utf-8-sig'))
assert marker['synthetic'] and marker['realRequests'] == 0
database = root / 'reader.sqlite'

def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

before = digest(database)
tables = {}
with closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True)) as db:
    db.execute('PRAGMA query_only=ON')
    version = db.execute('PRAGMA user_version').fetchone()[0]
    assert version == 29
    for (name,) in db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"):
        assert re.fullmatch(r'[A-Za-z_][A-Za-z_0-9]*', name), name
        columns = [dict(zip(['ordinal', 'name', 'type', 'notNull', 'default', 'primaryKey'], row))
                   for row in db.execute(f'PRAGMA table_info("{name}")')]
        references = [dict(zip(['id', 'sequence', 'table', 'from', 'to', 'onUpdate', 'onDelete', 'match'], row))
                      for row in db.execute(f'PRAGMA foreign_key_list("{name}")')]
        tables[name] = {'columns': columns, 'foreignKeys': references,
                        'rows': db.execute(f'SELECT count(*) FROM "{name}"').fetchone()[0]}
    integrity = db.execute('PRAGMA foreign_key_check').fetchmany(1)
    assert not integrity, integrity
assert digest(database) == before
result = {
    'verified': True, 'researchOnly': True, 'implemented': False,
    'databaseReadOnly': True, 'databaseUnchanged': True,
    'syntheticLibrary': str(root), 'databaseSha256': before, 'schema': version,
    'tables': tables,
    'embeddedIdentityFieldsRequiringExplicitMapping': {
        'ideas': ['attachments', 'explanation_id'],
        'idea_revisions': ['context'],
        'idea_runs': ['snapshot', 'settings', 'parent_id'],
        'idea_drafts': ['name', 'body'],
        'ai_explanations': ['settings', 'profile', 'context', 'parent_id', 'reply_to', 'topic_id'],
        'ai_drafts': ['topic_id'],
        'analysis_jobs': ['source_json'],
        'analysis_outputs': ['source_json', 'settings_json', 'profile_json', 'reused_from'],
        'reports': ['settings_json', 'dependency'],
        'report_versions': ['parsed_json', 'profile_json'],
        'companion_settings': ['config'],
        'book_versions': ['book_id', 'family_id', 'parent_book_id'],
    },
    'warning': 'Embedded-field list is a research checklist, not a complete or executable remapping contract. Check actual columns and codecs before implementation.',
    'credentialsRead': False, 'sourceTextRead': False,
}
for name, fields in result['embeddedIdentityFieldsRequiringExplicitMapping'].items():
    assert set(fields) <= {column['name'] for column in tables[name]['columns']}, name
assert not a.output.exists()
a.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'verified': True, 'tables': len(tables), 'schema': version, 'databaseUnchanged': True}))
