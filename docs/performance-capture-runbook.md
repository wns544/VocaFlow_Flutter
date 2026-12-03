# S23U CPU and frame-jank root-cause capture

## Current status (2026-12-04)

- Read-only ADB check sees S23U package `com.vocaflow.app` at 1.0.80 (87).
- The foreground is the lock activity; the study route is not available for a
  frame or touch measurement. VocaFlow was sleeping at 0.0% process CPU across
  a short background sample. Battery sensor temperature was 28.8–28.9 C; this
  is not the Thermal Guardian CPU/skin sensor and cannot confirm the reported
  in-study heat issue is fixed.
- Current profile APK: `build/app/outputs/flutter-apk/app-profile.apk`, built
  from 1.0.89+96 with `VOCA_PERFORMANCE_PROBE=true`. It has not been installed.
- SHA-256: `062C8EE3C4361EE9C8D0A3A26E61F72E46EA70D10AC7F7077ADF9F9B1C02F65B`.
- The profile APK and currently installed S23U APK have matching signer SHA-256
  `a8f51802be6d59e8b43492c2bf8da481d424187ead9b82d1f5b360e20e0eb30a`.
- The profile-only recovery now includes `large_local_store_v1` and uses a
  version-specific recovery directory. Do not install until the current S23U
  local session is read and compared with the latest server checkpoint.
- No production heat fix has been deployed from this measurement work.
- Startup now decodes the large local book snapshot away from Flutter's UI
  isolate (native `compute`) or browser main thread (dedicated worker). If the
  worker/isolate falls back or rejects the stored snapshot, the startup summary
  includes a bounded warning type and platform; it never includes card text.
- The Web release build and Android profile APK compile with this change. The
  profile APK has not been installed, and no active-study before/after frame or
  temperature comparison has been captured yet.

The 2026-10-25 capture below is historical evidence, not the current device
baseline.

## Preservation gate

Pause new study decisions. Read the current UI, the latest completed local
checkpoint in diagnostics, and the S23U server head. Match the run, action
sequence, queue/current card and last committed action, not just the visible
count. Snapshot server data read-only to an external private folder.

The first pre-profile snapshot (`vocaflow-learning-20261025-preprofile-gate.json`)
showed 64/122 against UI 88/122 and FAILED the gate. Waiting for foreground
persistence/upload yielded the final `vocaflow-learning-20261025-install-baseline.json`:
round 2, 88/122, decision sequence 94, remaining 34. The local diagnostic
checkpoint matched server run ID, sequence, queues, memorized IDs, unknown
IDs and undo history; pending upload count was zero. This final snapshot,
not any intermediate 64/68/84 snapshot, is the installation baseline.
Do not stop the process, install, log out, clear storage, or restore from
cloud while the latest local decisions are unaccounted for.

After passing the gate, compare signing certificates against the installed
APK and install the profile APK with `adb install --no-streaming -r`. No
uninstall. First Dart store load is blocked until native code copies the
existing local preferences, `book_archives`, and `large_local_store_v1` to a
version-specific folder under `performance-diagnostics` and verifies SHA-256.
Copy that folder to PC and verify the manifest again. This is additional
protection, not a substitute for the pre-install gate.

Historical 1.0.73 capture: its first-run backup was pulled to CreatorTemp as
`vocaflow-recovery-v80`; all 13 file sizes and SHA-256 values passed.
Preferences alone were 84,787,630 bytes. Signing certificates matched before
that data-preserving install.

## Build and access

`flutter build apk --profile --dart-define=VOCA_PERFORMANCE_PROBE=true`

Profile uses the existing `legacyDevice` signing configuration. Android's
profile manifest enables profileable and a guarded measurement bridge;
release/web cannot start the probe. The default state is off. Do not deploy
the measurement build to web or another device automatically.

Use the locally forwarded Dart VM service (`flutter attach --profile` or the
VM service address from logcat plus `adb forward`). Keep its ephemeral auth
URI private and remove forwards after use. The profile-only service extension
`ext.vocaflow.performance` accepts `status`, `startBaseline`, `startJava`,
and `stop` with the main isolate ID. It returns only counters/status. It does
not expose arbitrary application methods or filenames.

`dart run tools/capture_profile_cpu.dart <local-service-uri> <private-output-dir> --start-java`

This collects a 20-second Dart sample and coordinates ART sampling without
leaving the current study route. It never generates a learning decision.
Use `--start-baseline` instead for counters/spans without ART sampling.
The CLI temporarily enables the VM CPU profiler when its flag is false and
restores that flag afterwards. The first two captures had the VM profiler
disabled and must not be interpreted as missing Dart CPU usage.
Short-lived isolates can disappear before collection: missing samples are
reported and cannot be used to exclude Dart worker work.

The settings page also provides temporary baseline / Java capture / stop
buttons. These are fallback controls; navigation itself should not be mixed
into a supposedly idle-study measurement.

## Bounded evidence and comparison

- Baseline: no Java method sampling; counters/spans/frame timings only.
- Trace: same counters, plus Android `Debug.startMethodTracingSampling` with
  a 2 ms interval and a 6 MB buffer. Native watchdog stops tracing after 30 s
  even if Dart is delayed. Dart metadata has a separate 2 MB byte cap.
- No trace data is written to SharedPreferences or the normal diagnostics
  journal. Buffers are exported only after collection stops. Incomplete
  captures lack `complete.json`; dropped/empty samples must be disclosed.
- Native counters report process CPU milliseconds, monotonic elapsed time,
  battery temperature, USB/AC status and heap usage. CPU percentage is per
  single core, not the entire multicore phone.
- Correlate decision enqueue/start/finish, storage phase latency, mutation
  queue depth, current stored action sequence, and learning download/apply/
  upload spans with Dart and Android sampled stacks.
- Use Android Studio to import `android-methods.trace`. Native functions not
  represented by ART require a supported Perfetto/native stack capture;
  elapsed time alone does not attribute CPU to Java, disk IO, or native audio.

Pull `performance-diagnostics/capture-*` using ADB from the app's external
files directory. `dart run tools/summarize_performance.dart <capture-dir>`
reports CPU deltas, queue peaks and latency percentiles without Firebase.
`dart run tools/summarize_art_trace.dart <android-methods.trace>` reports
dual-clock ART v3 sampled thread CPU with overflow/malformed-record checks.
Format reference: https://android.googlesource.com/platform/art/+/002aca7141e7baf488b02f330b307f059c47a84d/tools/dmtracedump/tracedump.cc

Compare like-for-like conditions, with warm-up excluded. If instrumentation
adds >=5 percentage points of a core, increase the ART sampling interval or
use shorter captures; do not call measurement-induced load the app defect.
At 39.5 C stop the user's reproduction and measurement workload. Do not
discard pending learning or declare its preservation based on a UI count.

User directly performs 3-5 minutes of ordinary study after idle/Home/resume
checks. The operator makes no judgments. A release fix is designed only
after linking high CPU to actual sampled functions and repeated operations.
No server protocol/rules changes, GitHub push, or release publication in this
measurement phase. The eventual 1.0.74 release needs separate 15-minute
ordinary-study, restart, offline/retry, progress and server-ack verification.
