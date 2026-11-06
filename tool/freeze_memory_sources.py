"""Freeze exact diagnostic inputs; verify an isolated build against authoring files."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
from source_manifest_inputs import source_inputs
from diagnostic_provenance import (ENTRIES, digest, regular_path, validate_scope, write_new,
                                  measurement_source_parity, measurement_inputs)

parser = argparse.ArgumentParser()
parser.add_argument('--workspace', type=Path, required=True)
parser.add_argument('--reference-source', type=Path, required=True)
parser.add_argument('--library', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--entry', choices=ENTRIES, default='lib/full_app_diagnostics_main.dart')
parser.add_argument('--evidence-input', action='append', type=Path, default=[])
args = parser.parse_args()
workspace, reference, library = (regular_path(x) for x in (args.workspace, args.reference_source, args.library))
assert workspace.name.startswith('bandu-build-')
marker_path = validate_scope(args.entry, args.library)
assert (workspace / args.entry).is_file(), 'Diagnostic entry is missing'
files = source_inputs(workspace)
assert {p.relative_to(workspace) for p in files} == {
    p.relative_to(reference) for p in source_inputs(reference)
}, 'Diagnostic and authoring input inventories differ'
hashes = {}
for path in sorted(files):
    relative = path.relative_to(workspace).as_posix()
    actual_digest = hashlib.sha256(path.read_bytes()).hexdigest()
    assert hashlib.sha256((reference / relative).read_bytes()).hexdigest() == actual_digest, relative
    hashes[relative] = actual_digest
measurement, reference_measurement = measurement_source_parity(workspace, reference)
evidence = measurement_inputs(marker_path, args.evidence_input, library, reference)
result = {'entry': args.entry, 'library': str(library),
          'marker': marker_path.name, 'markerSha256': digest(marker_path),
          'workspace': str(workspace), 'referenceSource': str(reference),
          'referenceSourceVerified': True, 'sourceOnly': True,
          'frozenAtUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(), 'files': hashes,
          'measurementFiles': measurement, 'referenceMeasurementFiles': reference_measurement,
          'measurementInputs': evidence}
assert not args.output.exists(), 'Never overwrite source evidence'
write_new(args.output, result)
print(json.dumps({'verified': True, 'files': len(hashes), 'sourceManifest': str(args.output)}))
