The dedicated v058 selective-restore memory fixture is prepared; no App memory
result is claimed by preparation or by the Python auditor's guard tests.
Historical runs and their outputs remain read-only.

The existing fresh `bandu-full-v058-restore-r1` contains one 20,000,000 UTF16-unit
source (56,800,000 bytes, fixed SHA256), 1,000 prebuilt synthetic AI results
(67,436,000 payload bytes including one 3,500,000-byte result), 20 personal
notes and saved drafts. Payload construction occurs before the App starts.
The production workload reaches its reader and storage route, exports a real
archive, and performs four dependency-preview/cancel plus complete selective
copy/prepare/discard cycles. Only the last staged library is retained; the
active library is never replaced. No real or simulated network request occurs.

Use a final isolated build after coordinated runtime and measurement-tool
freeze. The launch and measurement must run serially with other native/App
workloads. The following commands are instructions, not execution evidence.

```powershell
$build = 'D:/codex-toolchains/builds/bandu-build-v058-validation-r1'
$reference = 'D:/codex-toolchains/authoring/bandu-build-v058-source'
$probe = 'D:/codex-toolchains/benchmarks/bandu-full-v058-restore-r1'
$env:PUB_CACHE = 'D:/codex-toolchains/pub-cache'
$env:TEMP = 'D:/codex-toolchains/temp/bandu'
$env:TMP = $env:TEMP
$env:PYTHONIOENCODING = 'utf-8'
Set-Location -LiteralPath $build

# Compare the prepared database SHA with marker.preparedDatabaseSha256 before
# launch. The App will migrate its explicitly synthetic schema12 copy to32.
$marker = Get-Content -LiteralPath "$probe/memory-probe-input.json" -Raw | ConvertFrom-Json
if ((Get-FileHash -LiteralPath "$probe/reader.sqlite" -Algorithm SHA256).Hash.ToLowerInvariant() -ne $marker.preparedDatabaseSha256) { throw 'Prepared fixture database changed before launch.' }

& D:/anaconda/python.exe tool/freeze_memory_sources.py --workspace $build --reference-source $reference --library $probe --entry lib/full_app_diagnostics_main.dart --evidence-input "$probe/original-before.json" --output artifacts/memory-restore-v058-sources-r1.json
& ./scripts/windows-task.ps1 -Task build -BuildTarget lib/full_app_diagnostics_main.dart
& D:/anaconda/python.exe tool/seal_memory_binaries.py --sources artifacts/memory-restore-v058-sources-r1.json --output artifacts/memory-restore-v058-sealed-r1.json
& ./scripts/benchmark-full-app.ps1 -LibraryPath $probe -NoScreenshots -Sealed artifacts/memory-restore-v058-sealed-r1.json
& D:/anaconda/python.exe tool/verify_selective_restore_v058.py --memory-root $probe --sealed artifacts/memory-restore-v058-sealed-r1.json --output artifacts/memory-restore-v058-independent-r1.json

# Repeat after an ordinary Release build replaces the workspace build output.
& D:/anaconda/python.exe tool/verify_preserved_memory.py artifacts/memory-restore-v058-sealed-r1.json --output artifacts/memory-restore-v058-preserved-r1.json
```

The new v058 auditor requires `--sealed` even though the common launcher keeps
older restore-workload compatibility without it. The shared sealed-launch
verifier binds the recorded PID and observed executable module to the exact
preserved Release bundle. It rechecks the whole pre/post bundle, measurement
code, immutable inputs, manifest hash and initial launch-provenance snapshot.
The sampler launches that preserved bundle rather than a mutable Release path.

Every raw CSV row must contain the same lowercase `pid`, monotonic elapsed and
UTC times, working set, private commit, OS lifetime peaks and child count.
The auditor independently reconciles all four sampled/lifetime WS/private
summary peaks. It rejects missing fields, other PIDs, noninteger counters,
counter decreases, intervals over 1.5 seconds and UTC/elapsed drift over250ms.
These are evidence-consistency bounds for the sampler, not product latency
targets. Unexpected child processes invalidate the measurement; the polling
interval remains two seconds.

All 21 actual restore stages must appear in their original order. Each must
have an OS sample before and after it within1.5seconds. Stage/app/sampler clocks,
RSS bounds, marker/report identity, final stage and cycle stopwatches are
cross-checked. The output retains each phase's bracketing OS WS/private values
and raw-file hashes. Post-report bundle/tool rehashing may finish later than the
last CSV sample; that unsampled verification tail is reported separately.

The archive-entry SHA checks, entire canonical source offsets/hash, complete
1,000 generated bodies, staged SQL integrity/FKs/identity remapping, personal
draft retention and absence of activation/usage remain independently checked.
The result is append-only: an existing audit output is never overwritten.

This hidden callback/warm-up workload does not measure ordinary startup,
physical gesture latency, foreground FPS, Android PSS, ordinary-only steady
reading or an indefinite leak plateau. Report both working-set/private peaks,
phase coverage and the declared250/600MiB soft comparisons without relabeling
those targets as a guaranteed hardware requirement. Keep failed/partial roots;
another attempt requires a fresh prepared suffix and new evidence files.
