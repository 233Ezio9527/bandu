The v2 image workflows are prepared in fresh r2 roots. Preparation, static checks
and Python guard tests do not claim that the App or memory measurement ran.
Original r1 markers, inputs and earlier evidence remain intact.

The inputs reuse the exact previously fixed source bytes:

| Kind | Ordinary | Pressure |
| --- | --- | --- |
| PDF | 500 pages / 253,323,029 B | 10,000 pages / 2,140,740,031 B |
| CBZ | 1,000 pages / 504,768,933 B | 10,000 pages / 2,121,754,060 B |

The 500-page PDF remains in pdf-v058-inputs-r1; v2 does not regenerate it.
prepare_image_memory_v058.py --suffix r2 --reuse-inputs-r1 checks all four
complete source hashes and independently inspects PDF text/JPEG samples. These
are JPEG-backed synthetic files with per-page vector text and recorded image
sizes/resource reuse, rather than padding or blank pages. The input manifest
describes resource reuse; unique photographs on every pressure page are not
claimed. Each fresh root contains preparation-audit.json, to be preserved with
its marker and the fixed input manifest before execution.

The complete BanduApp first reaches an actionable empty shelf. For each source,
the actual BookImportJob copies at least 8 MiB, is cancelled, and records copied
chunks, the partial staged file, the cleaned file list and a SQLite snapshot.
The consumed chunks and actual staged-file prefix have matching SHA256 hashes;
the auditor independently rehashes that prefix from the unchanged source.
The same immutable source is imported by a new production job. Existing books,
fingerprints and comic indexes must survive cancellation unchanged.

PDF also closes the real reader after at least eight indexed pages, awaits its
production native/index closure futures, and saves the paused SQL prefix.
Reopening resumes that prefix. The auditor compares every committed page
coordinate/hash before and after resumption, and checks all final known
canonical text/blocks. These two cancellation setup open/close pairs are
reported separately. The normal reading workload still consists of exactly
30 open/close cycles alternating the books, 15 cycles per book. Thus PDF has
32 actual open/close pairs including its two setup pairs; comic has 30.
Neither workload is described as 30 cycles for each book.

Every normal cycle records actual zoom, pan and reset results. PDF uses public
viewer controllers and records render matrices, source anchors, visible preview
pages and cached pixel bytes. Comic injects synthetic two-finger sequences
through production hit testing and reads the actual InteractiveViewer transform.
Its scroll mode opens the production original-image dialog and waits for that
bitmap to decode. Paged/spread zoom is reset with inverse gestures; scroll zoom
closes its normal dialog. PDF reset retains page/fraction/x/zoom within
.02/.02/.005; comic retains the source page/top within four logical pixels and
its main transform within .02 scale/four pixels.
PDF resets the existing controller viewport without reopening its native document.

Each book also performs a 24-step continuous scrolling segment in addition to
60 distant jumps. Every step records actual viewport/scroll offsets and visible
decoded source pages. The auditor requires increasing raw offsets, at least
three distinct rendered source pages and the full step sequence. These bounded
segments are execution samples, not an indefinite soak. No forced GC or
diagnostic cache clearing is used. Normal production comic disposal clears its
own image cache/session files; the diagnostic waits for closure and records the
remaining resources.

Run the two App cases separately and serially after final source freeze. Native
validation and another Release build must not overlap a memory run. Replace the
build path if root chooses another final isolated mirror. The commands below
are instructions, not evidence that they completed.

```powershell
$build = 'D:/codex-toolchains/builds/bandu-build-v058-validation-r1'
$reference = 'D:/codex-toolchains/authoring/bandu-build-v058-source'
$oracle = 'D:/codex-toolchains/benchmarks/pdf-v058-inputs-r1/manifest.json'
$env:PUB_CACHE = 'D:/codex-toolchains/pub-cache'
$env:TEMP = 'D:/codex-toolchains/temp/bandu'
$env:TMP = $env:TEMP
$env:PYTHONIOENCODING = 'utf-8'
Set-Location -LiteralPath $build

$probe = 'D:/codex-toolchains/benchmarks/pdf-v058-modes-r2'
& D:/anaconda/python.exe tool/freeze_memory_sources.py --workspace $build --reference-source $reference --library $probe --entry lib/pdf_diagnostics_main.dart --evidence-input $oracle --evidence-input "$probe/preparation-audit.json" --output artifacts/memory-pdf-v058-sources-r2.json
& ./scripts/windows-task.ps1 -Task build -BuildTarget lib/pdf_diagnostics_main.dart
& D:/anaconda/python.exe tool/seal_memory_binaries.py --sources artifacts/memory-pdf-v058-sources-r2.json --output artifacts/memory-pdf-v058-sealed-r2.json
& ./scripts/benchmark-pdfs.ps1 -LibraryPath $probe -Sealed artifacts/memory-pdf-v058-sealed-r2.json
& D:/anaconda/python.exe tool/verify_pdf_index_pressure.py --root $probe
& D:/anaconda/python.exe tool/verify_pdf_modes_memory.py $probe
& D:/anaconda/python.exe tool/verify_image_memory_v058.py --kind pdf --root $probe --sealed artifacts/memory-pdf-v058-sealed-r2.json --output artifacts/memory-pdf-v058-independent-r2.json

$probe = 'D:/codex-toolchains/benchmarks/comics-v058-modes-r2'
& D:/anaconda/python.exe tool/freeze_memory_sources.py --workspace $build --reference-source $reference --library $probe --entry lib/comic_diagnostics_main.dart --evidence-input $oracle --evidence-input "$probe/preparation-audit.json" --output artifacts/memory-comic-v058-sources-r2.json
& ./scripts/windows-task.ps1 -Task build -BuildTarget lib/comic_diagnostics_main.dart
& D:/anaconda/python.exe tool/seal_memory_binaries.py --sources artifacts/memory-comic-v058-sources-r2.json --output artifacts/memory-comic-v058-sealed-r2.json
& ./scripts/benchmark-comics.ps1 -LibraryPath $probe -Sealed artifacts/memory-comic-v058-sealed-r2.json
& D:/anaconda/python.exe tool/verify_image_memory_v058.py --kind comic --root $probe --sealed artifacts/memory-comic-v058-sealed-r2.json --output artifacts/memory-comic-v058-independent-r2.json

# Repeat after ordinary Release output replaces the diagnostic build.
& D:/anaconda/python.exe tool/verify_preserved_memory.py artifacts/memory-pdf-v058-sealed-r2.json --output artifacts/memory-pdf-v058-preserved-r2.json
& D:/anaconda/python.exe tool/verify_preserved_memory.py artifacts/memory-comic-v058-sealed-r2.json --output artifacts/memory-comic-v058-preserved-r2.json
```

The v2 image auditor requires --sealed and rehashes complete preserved runtime
and binaries, measurement tools/samplers/guards, and marker/oracle/prep inputs.
It also checks phase JSONL against the report, cancelled-import SQL, paused/final
PDF canonical SQL, real render/anchor changes, release samples, the closed-DB
SHA and every OS summary field against raw CSV. Phase timestamps must have an
OS sample within 1.5 seconds. Child processes are polled every two seconds;
an unexpected child fails measurement. Shared verify_sealed_launch also binds the
actual recorded PID/module to the preserved Release bundle and checks complete
pre/post bundle, measurement-code and input hashes. Every CSV row must carry
that same PID and a time inside its observed launch interval.

Report full-run sampled and OS-lifetime working-set/private-commit peaks,
reading-window median/P95/peak, and closed-cycle medians/ranges. The 250/450/600
MiB comparisons remain soft diagnostic targets. A mixed ordinary/pressure
process cannot isolate an ordinary-only steady-state peak. The sampler stops
the process after successful closed-library reporting, so measurement ends at
report completion, before launcher termination, rather than natural exit.

Hidden warm-up frames, callbacks and synthetic pointer events do not measure
physical gesture latency, foreground FPS, Android PSS or integrated-GPU
qualification. Physical Android validation remains deferred as agreed. Retain
failed/partial runs and retry with a newly marked root; never reset a database,
report, snapshot or preservation directory to reuse an old run name.
