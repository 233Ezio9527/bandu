"""Read-only production startup check. Records counts, never book text or keys."""
import argparse
import json
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('mode', choices=['capture', 'verify'])
parser.add_argument('database', type=Path)
parser.add_argument('baseline', type=Path)
parser.add_argument('--target-version', type=int, default=10)
args = parser.parse_args()


def metadata(path):
    if not path.exists():
        return {'exists': False}
    with sqlite3.connect('file:' + path.resolve().as_posix() + '?mode=ro', uri=True) as connection:
        connection.execute('BEGIN')
        result = {'exists': True, 'schemaVersion': connection.execute('PRAGMA user_version').fetchone()[0]}
        result['counts'] = {table: connection.execute(f'SELECT count(*) FROM {table}').fetchone()[0]
                            for table in ('books', 'blocks', 'quotes')}
        return result


current = metadata(args.database)
if args.mode == 'capture':
    args.baseline.write_text(json.dumps(current, indent=2), encoding='utf-8')
    print(json.dumps(current))
else:
    previous = json.loads(args.baseline.read_text(encoding='utf-8'))
    if not current.get('exists') or current.get('schemaVersion') != args.target_version:
        raise ValueError(f'The new application did not open a schema-{args.target_version} library')
    if previous.get('exists') and previous.get('counts') != current['counts']:
        raise ValueError('Library counts changed during startup verification')
    snapshot = None
    old_version = previous.get('schemaVersion')
    if old_version and old_version < args.target_version:
        candidates = sorted((args.database.parent / 'migration-backups').glob(f'reader-v{old_version}-*.sqlite'))
        if not candidates:
            raise ValueError('Upgrade recovery snapshot is missing')
        snapshot = candidates[-1]
        if metadata(snapshot) != previous:
            raise ValueError('Recovery snapshot does not match the pre-upgrade library')
    print(json.dumps({'verified': True, 'before': previous, 'after': current,
                      'recoverySnapshot': str(snapshot) if snapshot else None}, ensure_ascii=False))
