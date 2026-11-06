"""Read-only checks for synthetic credential-slot evidence, independent of Dart."""
import hashlib
import json
import re
import sqlite3
from contextlib import closing
from pathlib import Path


def profile_slot(db, profile_id, *, require_fresh=False, portable=False):
    rows = db.execute(
        'SELECT CASE WHEN length(config)<=16384 THEN config END,length(config) '
        'FROM api_profiles WHERE id=?',
        (profile_id,),
    ).fetchall()
    assert len(rows) == 1 and isinstance(rows[0][0], str)
    assert 0 < rows[0][1] <= 16384
    profile = json.loads(rows[0][0])
    assert isinstance(profile, dict) and profile['id'] == profile_id
    if portable:
        assert 'credentialRef' not in profile
        return profile_id
    slot = profile.get('credentialRef')
    if slot is None:
        assert not require_fresh
        slot = profile_id
    assert isinstance(slot, str) and re.fullmatch(r'[A-Za-z0-9_-]{1,128}', slot)
    assert not re.fullmatch(r'CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]', slot, re.I)
    if require_fresh:
        assert re.fullmatch(r'credential_[0-9a-f]{32}', slot)
        assert slot != profile_id
    return slot


def audit_portable_profiles(db):
    counts = {}
    for table, field in {
        'api_profiles': 'config', 'ai_explanations': 'profile',
        'analysis_outputs': 'profile_json', 'report_versions': 'profile_json',
    }.items():
        counts[table] = 0
        for raw, length in db.execute(
            f'SELECT CASE WHEN length({field})<=16384 THEN {field} END,'
            f'length({field}) FROM {table}',
        ):
            assert isinstance(raw, str) and 0 < length <= 16384
            value = json.loads(raw)
            assert isinstance(value, dict) and 'credentialRef' not in value
            counts[table] += 1
    return counts


def audit_cipher(directory, profile_id, expected_sha, synthetic_plaintext,
                 *, require_fresh=False):
    directory = Path(directory).resolve(strict=True)
    assert re.fullmatch(r'[0-9a-f]{64}', expected_sha)
    assert isinstance(synthetic_plaintext, str) and synthetic_plaintext
    with closing(sqlite3.connect(
        (directory / 'reader.sqlite').as_uri() + '?mode=ro', uri=True,
    )) as db:
        slot = profile_slot(db, profile_id, require_fresh=require_fresh)
    secrets = directory / 'secrets'
    secret = secrets / f'{slot}.secret'
    assert not secrets.is_symlink() and not secrets.is_junction()
    assert not secret.is_symlink() and not secret.is_junction()
    assert secret.resolve(strict=True).is_relative_to(directory)
    assert secret.is_file() and 0 < secret.stat().st_size <= 65536
    data = secret.read_bytes()
    assert hashlib.sha256(data).hexdigest() == expected_sha
    assert synthetic_plaintext.encode('utf-8') not in data
    return {'logicalProfileId': profile_id, 'credentialSlot': slot,
            'cipherSha256': expected_sha, 'plaintextAbsent': True}
