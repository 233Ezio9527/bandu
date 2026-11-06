"""Independent credential-capsule checks for public synthetic fixtures only."""
import base64, hashlib, json, struct
from pathlib import Path
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

def audit_capsule(file, password, database, profile, credential):
    raw = Path(file).read_bytes()
    assert 28 <= len(raw) <= 2 * 1024 * 1024 + 4124
    assert raw[:8] == b'BANDUK1\n'
    size, = struct.unpack('<I', raw[8:12])
    assert 2 <= size <= 4096
    header = raw[:12 + size]
    m = json.loads(raw[12:12 + size])
    with Path(database).open('rb') as stream:
        database_sha = hashlib.file_digest(stream, 'sha256').hexdigest()
    assert m['format'] == 'bandu-credentials' and m['version'] == 1
    assert m['cipher'] == 'AES-256-GCM' and m['kdf'] == 'PBKDF2-HMAC-SHA256'
    assert m['iterations'] == 600000 and m['databaseSha256'] == database_sha
    assert m['profiles'] == 1 and 2 <= m['plainBytes'] <= 2 * 1024 * 1024
    assert len(raw) == len(header) + m['plainBytes'] + 16
    salt = base64.b64decode(m['salt'], validate=True)
    nonce = base64.b64decode(m['nonce'], validate=True)
    assert len(salt) == 16 and len(nonce) == 12
    key = hashlib.pbkdf2_hmac('sha256', password.encode('utf-8'), salt, 600000, 32)
    body = AESGCM(key).decrypt(nonce, raw[len(header):], header)
    assert len(body) == m['plainBytes'] and json.loads(body) == {profile: credential}
    assert credential.encode('utf-8') not in raw
    return {'verified': True, 'databaseSha256': database_sha, 'profiles': 1,
            'bytes': len(raw), 'authenticatedHeaderAndDatabaseBinding': True}
