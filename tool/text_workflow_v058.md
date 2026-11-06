The text workflow revision2 extends the complete BanduApp Release workload. It
does not replace the original30opens/90jumps/1000historical rows or relabel a
hidden callback run as ordinary input-to-presented latency/FPS evidence.

The fresh fixture is prepared with:

```powershell
python tool/prepare_v058_text_pressure.py --output D:/codex-toolchains/benchmarks/bandu-full-v058-ui-pressure-r2 --workflow-v2
python tool/verify_v058_text_memory.py --root D:/codex-toolchains/benchmarks/bandu-full-v058-ui-pressure-r2 --prepare --output artifacts/text-memory-v058-independent-before-r2.json
```

The existing r1 is retained. Every retry needs a new never-used owned root,
ending in-rN for an integer N>=2, and a fresh independent before audit. Protocol
revision2 is distinct from that run number. The current r2 preparation has not
launched an app. Its schema12fixture upgrades through the actual production
ReaderStore when measured.

Root owns the serial build/freeze/seal/sampler sequence. Build the diagnostic
entry lib/full_app_diagnostics_main.dart, preserving its complete Release bundle
and every runtime source. The common measurement provenance also preserves
tool/prepare_v058_text_pressure.py, tool/verify_v058_text_memory.py,
tool/verify_v058_text_workflow.py, their negative tests, all sampler scripts,
and the explicit immutable marker/oracle/before inputs. In particular include
text-workflow-input.json, text-workflow-input/answer.md, original-before.json,
v1-ui-input.json, its cover.png/preview.pdf, and the independent before audit.
The frozen marker and answer are never rewritten after measurement preparation.
Every revision2 benchmark command must explicitly pass `-Sealed` with the actual
sealed manifest path. The sampler runs `root/binaries/bandu_reader.exe`, verifies
its observed OS process module, and records raw pre-launch plus completed bundle,
tool and immutable-input hashes. The shared Python `verify_sealed_launch` checks
those exact paths/bytes/PID/clocks; the text auditor also binds every OS CSV PID
and sample timestamp to that launch. A retained manifest boolean does not replace
an observed sealed executable launch.

The common v2sampler launches a visible window, with memory sampling already
active. At the real initial shelf, the probe writes text-workflow-ready.json.
Sky must activate the actual app, then write text-workflow-start.json with:

```json
{"format":"text-workflow-v058-start","processId":1234,"nonce":"COPY_ACTUAL_READY_NONCE","operator":"Sky"}
```

Use the actual readyPID/nonce, within90seconds. The diagnostic never calls a
focus/ShowWindow API. GetForegroundWindow/GetWindowThreadProcessId must observe
its own process at start and every additional workflow stage. These are finite
OS observations, not continuous physical-visibility proof. Startup/gate waits,
FFI allocation, recording, screenshots, warm-up frames and other instrumentation
remain inside the sampled lifetime; no overhead or wait is subtracted.

After the unchanged30cycles, the same process performs these extra phases:

* Copy the56.8MB/20M-unit original through the real BookImportJob, cancel after
  at least1MiB, and verify no book is published and temporary copy is removed.
* Repeat the real copy and incremental index, cancel after a written partial
  batch, retain its actual cancelled book and complete owned source, then
  reselect/reimport to a distinct ready book. Cancellation is not falsely
  presented as resumable in-place indexing.
* Open the recovered book with the production shelf callback. A dispatched
  framework mouse drag crosses two actually mounted source paragraphs; the
  real SelectionArea/Main path saves a quote and explains that selected range.
* A socket-free local ChatRequest subclass yields the fixed3,500,000ASCII-byte
  Markdown response in actual asynchronous file chunks. First/tail gates retain
  the active stream while production fixed-page buttons and font controls work.
  The stream progresses during reading. Source ranges/geometry/chunk counts and
  observation clocks are recorded before each common OS-sampled phase.
* The actual bounded AiMarkdown viewport scrolls through the response and to its
  terminal marker. Raw scroll positions, rendered tail text/rectangle, content
  hash and a PNG are retained. This is a deliberately chosen stress population;
  the original requirements contain no numerical minimum long-response size.
* The actual Main-owned AnalysisController estimates/prepares the recovered
 20M-unit book, dispatches one locally controlled packet, receives pause-after-
 current, then retains the active packet while the foreground original reader
 advances again. Completing the one packet leaves the job paused, all later
 packets pending, and the original reading route usable.

Zero real network requests is separate from exactly2synthetic logical requests
and2complete usage-ledger rows. The new result/quote, API metadata, cancelled and
recovered books and one completed analysis packet remain present for independent
inspection. The original10kbooks/20ksegments/1000history rows are compared through
their exact old identity sets and fields; the new rows cannot hide mutations in
those originals or be silently ignored.

Final verification still uses tool/verify_v058_text_memory.py with --baseline
and --sealed. It checks all353legacy phases plus17new phases, common OS samples,
raw JSONL sequence/timing, real payload chunk hashes, exact SQL/source/selection,
one paused analysis job, and2synthetic ledger rows. It compares the final closed
library with the pre-close SQL snapshot. Runtime-generated ready/start/events/
transport/probe/post.sqlite/PNGs are hashed by the post auditor, not claimed to
be pre-existing frozen inputs. Four workflowPNG frames also require actual
visual review; PNG signature/hash checks alone do not prove their appearance.

The instrumented process is a complete application memory workload using
production widgets/callbacks and framework pointer events. It does not provide
physical OS gestures, ordinary-binary latency, displayedFPS, integratedGPU,
physicalAndroid PSS or an indefinite leak guarantee. Regular/pressure image
workloads and ordinary-entry measurements retain their own independent gates.
