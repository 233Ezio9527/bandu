The independent prelaunch audit has passed for
`D:/codex-toolchains/benchmarks/bandu-full-v058-ui-pressure-r1`.

The append-only revision2 extension is documented in
[text_workflow_v058.md](text_workflow_v058.md). It retains this legacy contract
and adds real import cancellation/reselection, controlled streaming with actual
foreground observations, production paging/font/cross-paragraph selection, a
3.5MB displayed response tail and one background analysis packet. Its fresh
r2 fixture and before audit exist; actual app/OS measurements remain pending.
Zero network requests must not be confused with its two expected synthetic
logical requests and usage rows. The legacy r1 remains unchanged.
The app has not been run by this preparation task. The before-evidence is
`artifacts/text-memory-v058-independent-before-r1.json`, generated read-only
while the prepared schema-12 database still had SHA-256
`82f287a5dd55323259fb78277fc8142201347615e888526b22157ea4bfa0b564`.

This workload contains 10,000 real original files, 20,000 independently cut
synthetic source segments, 20M canonical UTF-16 units, 1,000 complete generated
AI history rows and 4,068,000 history characters. The main text occupies 4,908
canonical blocks, the largest 4,075 UTF-16 units. Its independent UTF-16LE digest
is `96d8540c2b193c5d25572e2dfd9ebb1f14cc60fa3ae4f33162689db66639c467`.
The original UTF-8 file is 56,800,000 bytes and hashes to
`68dcc77ddd6b9e92db4ad45fa3596920cf3c0b18a0e097d52d2c518f00d1f8bb`.

The auditor compares all physical originals, every canonical block, scalar-safe
gap-free chapter coordinates, the raw content and all persisted columns of all
1,000 historical rows, and original settings/metadata table rows. It streams
one block/history row at a time with a 4 MiB SQLite page-cache limit. Default
reading options may become explicit after normal UI saves; final comparisons
use their original semantics while companion settings and unselected metadata
remain byte-exact. Normal read ranges/visits may accumulate and are not confused
with generated or paid work. Final source position is checked at zero after the
last actual progress jump, with no API, new books, covers, personal-record or
history mutation.

After the final isolated source is stable, run serially from the actual build
mirror, using the normal toolchain/dependency preparation first. These commands
are plans, not a claim that the native workload has passed.

```powershell
$build = 'D:/codex-toolchains/builds/bandu-build-v058-validation-r1'
$reference = 'D:/codex-toolchains/authoring/bandu-build-v058-source'
$probe = 'D:/codex-toolchains/benchmarks/bandu-full-v058-ui-pressure-r1'
$env:PUB_CACHE = 'D:/codex-toolchains/pub-cache'
$env:TEMP = 'D:/codex-toolchains/temp/bandu'
$env:TMP = $env:TEMP
$env:PYTHONIOENCODING = 'utf-8'
Set-Location -LiteralPath $build
& D:/anaconda/python.exe tool/freeze_memory_sources.py --workspace $build --reference-source $reference --library $probe --output artifacts/memory-text-v058-sources-r1.json
& ./scripts/windows-task.ps1 -Task build -BuildTarget lib/full_app_diagnostics_main.dart
& D:/anaconda/python.exe tool/seal_memory_binaries.py --sources artifacts/memory-text-v058-sources-r1.json --output artifacts/memory-text-v058-sealed-r1.json
& ./scripts/benchmark-full-app.ps1 -LibraryPath $probe -NoScreenshots
& D:/anaconda/python.exe tool/verify_v058_text_memory.py --root $probe --baseline "$reference/artifacts/text-memory-v058-independent-before-r1.json" --sealed artifacts/memory-text-v058-sealed-r1.json --output artifacts/memory-text-v058-independent-r1.json
```

The final auditor requires exactly 353 ordered diagnostic phases: 30 reader
open/close cycles, 90 actual progress-dialog jumps, three AI answers expanded and
scrolled to their real final heading, and 192 UI lifecycle samples. Each of 30
separate cycle reports must record the same real reader State and source offset
through panel/toolbar/chrome changes. First and last cycles also restore the
linked night/original theme, show a native PDF text/image preview and skip its
publication, and confirm a bounded 2:3 crop before disposing the preview image.
Metadata, per-step settings, crop geometry, expected panel color, matching phase
timestamps and the absence of leftover dialogs are checked independently of a
`verified` flag.

OS CSV samples must match all reported sampled/lifetime-to-report peaks and
same-host UTC phase times. The output reports the 250 MiB private-commit soft
target truthfully, plus closed-cycle medians/ranges, without inventing a leak
growth threshold. Its preservation link rehashes all source/resource/platform/
vendored inputs and the complete sealed Release bundle, including `app.so`.
Recheck preserved files again after ordinary builds replace the build output.

```powershell
& D:/anaconda/python.exe tool/verify_preserved_memory.py artifacts/memory-text-v058-sealed-r1.json --output artifacts/memory-text-v058-preserved-r1.json
```

This is a hidden production-widget callback workload using warm-up frames, not
physical input, foreground FPS, integrated-GPU or Android PSS evidence. The UI
preservation steps begin at offset zero; the 90 navigation jumps are separate.
The 20k source segments are approximately 1,000 units each, so this fixture is
distinct from a single uninterrupted 20M-unit chapter. No arbitrary book has
been relabeled as the latter. The separate large-body selective-restore test
uses its own fresh fixture and auditor. Keep failed/partial roots and before
artifacts; a rerun needs a newly prepared root and new prelaunch fingerprints.
