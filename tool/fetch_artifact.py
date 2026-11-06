"""Fetch a trusted, SHA-256 pinned tool artifact using bounded range requests.

Only used to provision development tools on slow connections; not shipped.
"""
import concurrent.futures
import hashlib
from pathlib import Path
import sys
import time
import urllib.request


def main():
    url, destination, expected = sys.argv[1:]
    path = Path(destination)
    path.parent.mkdir(parents=True, exist_ok=True)
    request = urllib.request.Request(url, method="HEAD")
    with urllib.request.urlopen(request, timeout=30) as response:
        length = int(response.headers["Content-Length"])
    chunk_size = 1024 * 1024
    # Reuse complete chunks from an interrupted download. The final trusted
    # digest still verifies every byte before this artifact may be used.
    if path.exists():
        existing = path.stat().st_size
        if existing == length and hashlib.file_digest(path.open('rb'), 'sha256').hexdigest() == expected.lower():
            print(f'Already verified {path.name}', flush=True)
            return
        if existing < length:
            with path.open('rb') as source:
                for index in range(existing // chunk_size):
                    part = path.with_name(path.name + f'.part-{index}')
                    data = source.read(chunk_size)
                    if not part.exists() or part.stat().st_size != chunk_size:
                        part.write_bytes(data)

    def download(index):
        start = index * chunk_size
        end = min(start + chunk_size, length) - 1
        part = path.with_name(path.name + f".part-{index}")
        if part.exists() and part.stat().st_size == end - start + 1:
            return part
        for attempt in range(4):
            try:
                req = urllib.request.Request(url, headers={"Range": f"bytes={start}-{end}"})
                with urllib.request.urlopen(req, timeout=45) as response, part.open("wb") as out:
                    if response.status != 206:
                        raise ValueError("Server did not honor byte range")
                    while data := response.read(64 * 1024):
                        out.write(data)
                if part.stat().st_size != end - start + 1:
                    raise ValueError("Incomplete range")
                return part
            except Exception:
                if attempt == 3:
                    raise
                time.sleep(1)

    count = (length + chunk_size - 1) // chunk_size
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        parts = list(pool.map(download, range(count)))
    digest = hashlib.sha256()
    with path.open("wb") as out:
        for part in parts:
            with part.open("rb") as source:
                while data := source.read(64 * 1024):
                    digest.update(data)
                    out.write(data)
    if digest.hexdigest() != expected.lower():
        raise ValueError("Artifact checksum mismatch; do not use the file")
    print(f"Verified {path.name}: {length} bytes, SHA-256 {expected}", flush=True)
    for part in parts:
        part.unlink()


if __name__ == "__main__":
    main()
