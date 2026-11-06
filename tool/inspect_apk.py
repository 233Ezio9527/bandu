"""Inspect native ABIs and ELF load alignment without unpacking a large APK."""
import json
from pathlib import Path
import struct
import sys
import zipfile

apk = Path(sys.argv[1])
libraries = []
with zipfile.ZipFile(apk) as archive:
    for info in archive.infolist():
        if not (info.filename.startswith('lib/') and info.filename.endswith('.so')):
            continue
        with archive.open(info) as stream:
            header = stream.read(64)
            if header[:4] != b'\x7fELF' or header[5] != 1:
                raise ValueError('Unexpected native format')
            is_64 = header[4] == 2
            phoff = struct.unpack_from('<Q' if is_64 else '<I', header, 32 if is_64 else 28)[0]
            size, count = struct.unpack_from('<HH', header, 54 if is_64 else 42)
            if phoff + size * count > 256 * 1024:
                raise ValueError('Unexpected program-header size')
            stream.seek(phoff)
            alignments = []
            for _ in range(count):
                program = stream.read(size)
                if struct.unpack_from('<I', program)[0] == 1:
                    alignments.append(struct.unpack_from('<Q' if is_64 else '<I', program, 48 if is_64 else 28)[0])
        libraries.append({'path': info.filename, 'bytes': info.file_size,
            'minimumLoadAlignment': min(alignments),
            'supports16KiBElfAlignment': all(alignment >= 16384 for alignment in alignments)})
abis = sorted({library['path'].split('/')[1] for library in libraries})
print(json.dumps({'apk': str(apk), 'abis': abis, 'libraries': libraries,
    'note': 'ELF header validation only; device runtime and ZIP page alignment are separate checks.'}, indent=2))
