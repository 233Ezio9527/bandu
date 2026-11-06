Ordinary Windows performance evidence for0.58

Run from the058 authoring tree. This CLI does not click, activate windows,
capture screenshots, flush the OS cache, or kill the interactive application.
Sky supplies actual computer input and reviews retained pixels separately.

The prepared workload already exists at
`D:/codex-toolchains/benchmarks/bandu-perf-v058-r1`:1000 unique original files,
1000 actual book rows, main book id1 first in shelf order and3M UTF16 units.
Preparation read only the fixed schema12 synthetic navigation fixture and
checked all three published hashes. It cleared every legacy derived table.
No user library or credential was read.

Before measurements, seal the preserved normal release using its externally
recorded runner SHA256 (substitute the exact preserved path/hash). The manifest
must be outside the release directory, inside an owned058 authoring/build tree:

```powershell
python tool/ordinary_perf_v058.py seal-bundle --exe D:/codex-toolchains/builds/bandu-build-v058-EXACT/build/windows/x64/runner/Release/bandu_reader.exe --expected-exe-sha256 EXACT64HEX --output D:/codex-toolchains/builds/bandu-build-v058-EXACT/artifacts/ordinary-perf-normal-bundle.json
```

Every bundle file is recorded with its portable path, size and SHA256, including
`bandu_reader.exe`, `data/app.so` and `flutter_windows.dll`. Extra/missing files,
changed bytes, links, aliases and profile/debug executables are rejected. The
runner hash alone cannot identify the Flutter Dart application. Launch with the
expected full manifest:

```powershell
python tool/ordinary_perf_v058.py launch --root D:/codex-toolchains/benchmarks/bandu-perf-v058-r1 --exe D:/codex-toolchains/builds/bandu-build-v058-EXACT/build/windows/x64/runner/Release/bandu_reader.exe --expected-exe-sha256 EXACT64HEX --expected-bundle-manifest D:/codex-toolchains/builds/bandu-build-v058-EXACT/artifacts/ordinary-perf-normal-bundle.json --run-id setup01 --phase setup
```

Open the main book through the actual shelf. Wait for its migrated schema and
complete chapter directory, then close the app normally. The launcher waits for
exit and retains raw100ms memory samples, clocks, stdout/stderr, and SHA metadata.
Run `seal-setup` only after the app exits:

```powershell
python tool/ordinary_perf_v058.py seal-setup --root D:/codex-toolchains/benchmarks/bandu-perf-v058-r1
```

The seal requires schema32,1000 books, main chapters covering0..3M and zero AI
records. It saves only owned-fixture reading options(auto off/paged) and analysis
mode(none), keeping other options intact, then records a SQLite snapshot/hash.

Launch fresh normal processes with distinct run IDs and `--phase measurement`.
Use the same `--expected-bundle-manifest` and runner hash for every process.
The entire bundle is checked before launch and again after exit; setup sealing
and summary independently verify this identity for every run. Sky verifies the
visible shelf by actually opening the main book, uses real PageDown/PageUp
input, returns to shelf and reopens the book, and closes the app normally.
Wait for one observed native completion before the next input: queued observer
work can otherwise capture a newer native input and is rejected by summary.
Use at least three processes and enough page samples to assess a tail metric;
the tool reports actual sample counts and never invents a population P95.

An optional owned-root `ordinary-perf-ui-observations.json` can attribute actual
reopen clicks. Obtain inputSequence from the corresponding native event and
retain actual operator screenshots with their exact SHA256:

```json
{
  "format": "ordinary-perf-ui-observations-v058",
  "syntheticOnly": true,
  "operator": "Sky",
  "runs": [{
    "runId": "run01",
    "shelfInteractiveAndVisible": true,
    "reopenInputSequences": [12],
    "screenshots": [{"path":"screenshots/run01-reopened.png","sha256":"EXACT64HEX"}]
  }]
}
```

```powershell
python tool/ordinary_perf_v058.py summarize --root D:/codex-toolchains/benchmarks/bandu-perf-v058-r1 --runs run01 run02 run03 --observations ordinary-perf-ui-observations.json --output D:/codex-toolchains/benchmarks/bandu-perf-v058-r1/ordinary-perf-summary-r1.json
```

Startup uses the external QPC immediately before CreateProcess; the separate
OS FILETIME process-creation result is checked against native QPC/UTC. Page
latency uses the Win32 input-message QPC, never a Dart callback/FrameTiming
timestamp. Endpoint is one extra ordinary Flutter frame plus that application's
DwmFlush completion, including activation wait and observer overhead. It is a
conservative upper bound and says nothing about monitor photon response.

Foreground at arm/completion, visibility, monitor intersection, uncloaked
window, positive area, successful DWM and correct actual-input/view changes
are required. Foreground=false at request is allowed with its wait disclosed.
Reader samples require native `staleInputAtArm=false`,
`supersededAfterArm=false`, `inputMatchesExpectedAction=true`, and
`inputEligibleForReaderLatency=true`, plus a unique actual input sequence and
matching raw input/action/timestamp evidence. Startup requires the first two
fields false and the visibility qualifications; input sequence0 is valid there.
An explicit book-open request permits an operator-attributed reopen to restore
the same viewport; an unchanged viewport without an open request is rejected.
Rejected frames remain listed; native-dwm-error invalidates the entire run.
Logs reaching8192 rows are ineligible. Missing observer-closed leaves the log
marked incomplete even when already-flushed individual endpoints are usable.
FrameTiming is reported separately as a bounded framework sample.

Every accepted endpoint also requires the exact target frame's raster fence:
`rasterFenceMatched=true`, nonnegative matching target/fence frame numbers,
and a fence-arrival timestamp at or after that framework evidence. The target
must match the framework event's frame number. Missing/false fence or release
timing-batch-delay disclosure is ineligible. Raw `rasterFenceWaitMicros` remains
in included-frame evidence; neither that wait nor batched release timing
report delay is subtracted from conservative upper-bound latency.

Memory is this launched process's OS lifetime working-set/private-commit peak,
with raw samples retained; no process-tree aggregate is claimed. The launcher
must first observe process exit, then successfully perform a distinct final OS
query. Its raw row has `phase=after-process-exit` and the already-known exit code;
the summary checks that evidence instead of trusting a completeness boolean.
If the final OS read fails, existing samples remain, whole-lifetime coverage is
false, `completeMeasurement` is false, and the250MiB soft-target comparison is
unavailable. Fresh processes do not mean cold OS caches: input
construction and prelaunch SHA checks warm file caches on this same device.
Physical Android remains deferred and is never inferred from Windows results.
