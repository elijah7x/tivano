# Offline Hydra Scale Harness (`12 leads × 10 sub-agents`)

Repeatable offline benchmark referee for the [owner commission on sub-agent scale](../architecture/maintenance-triggers.md#owner-commission-sub-agent-scale-2026-12-13). It builds an optimized, Developer-ID-signed, isolated `Tivano Dev.app` from any source tree, launches it under the LaunchServices default file-descriptor soft limit (`RLIMIT_NOFILE=256`), opens the normal `1600 × 1000` main window with the sidebar expanded (default `--window` mode, or opt-in `--headless`), drives 12 Hydra leads delegating 10 sub-agents each (120 concurrent sub-agents) against deterministic offline fake providers while rotating lead-thread selection, and scores the run against the owner-commission acceptance thresholds.

## Architecture

| Component | Path | Responsibility |
| --- | --- | --- |
| In-app probe & window driver | `Tivano/App/Captures/ScaleProbe.swift` + minimal hooks in `Tivano/App/AppDelegate.swift` | Debug-only, isolated-run-only probe activated by `TIVANO_SCALE_PROBE_OUTPUT` and windowed replay mode activated by `TIVANO_SCALE_WINDOW=1`. Records `RLIMIT_NOFILE` soft/hard limits in the NDJSON `header` line. A background thread pings `DispatchQueue.main.async` every 5 ms (single in-flight guard) and records 0.5 ms fine buckets up to 50 ms, coarse buckets up to 5 s, max, exact stall counters (`>= 16, 33, 50, 100, 250, 1000 ms`), and per-stall events (`>= 33 ms`) into a pre-reserved 64-entry buffer (dropping on overflow so the main-thread ping closure never allocates). Appends 1 Hz NDJSON snapshots (`phys_footprint`, RSS, open FDs via `PROC_PIDLISTFDS`, Mach thread count, `stalls`, `stalls_dropped`, `rotations_ms`, `rotations_dropped`) from a background serial queue, plus a final `summary` line flushing pending stalls/rotations on termination (`willTerminateNotification`, `SIGTERM`, or `atexit`). When `TIVANO_SCALE_WINDOW=1` is set in `--control-replay`, keeps `.regular` activation policy, opens the normal `ThreadWindow` (`RootView`) at `1600 × 1000` with the sidebar expanded (brought to front once at launch), and rotates selection across lead threads every `TIVANO_SCALE_ROTATE_SECONDS` seconds (default 5 s), recording a rotation timestamp (pre-reserved 16-entry buffer) whenever `model.openThread` actually switches threads. When `TIVANO_SCALE_WINDOW` is unset, leaves existing `.accessory` replay checks completely unchanged. |
| Fake lead | `scripts/fixtures/hydra_scale/scale_lead.py` | Offline Claude Code `stream-json` lead (lock-free, no network). On the first prompt emits a ` ```hydra ` delegation block of `M` tasks: a configurable writer fraction owning `scale/<lead>-<i>.txt` and the remainder read-only (`files: []`). On the follow-up carrying settled reports, replies briefly with no delegation. |
| Fake head | `scripts/fixtures/hydra_scale/scale_head.py` | Offline sub-agent speaking Codex `app-server` JSON-RPC by default (also supports Claude `stream-json` and ACP JSON-RPC 2.0). Deterministic with `--seed`. Streams 1–12 word `agentMessage` deltas at `R` deltas/s for `D` seconds, emits a tool call with `N` output lines every `T` seconds, writes `scale/<lead>-<i>.txt` inside its working directory for writer tasks, and finishes with the Hydra v2 three-line report trailer. |
| Fake OpenAI endpoint | `scripts/fixtures/hydra_scale/scale_openai_endpoint.py` | Stateless loopback `ThreadingHTTPServer` (`127.0.0.1`, ephemeral port) serving OpenAI Chat Completions SSE (`/v1/chat/completions`) and `/v1/models` for `--head-provider tivanoCode`. Mirrors `scale_head.py`'s load shape and determinism from `SCALE_HEAD` brief lines, derives round state from `role == "tool"` messages in the request, and picks the `bash`/`write` tools from the request's `tools` array. |
| Benchmark runner | `scripts/perf/hydra_scale_bench.py` + `scripts/perf/hydra_scale_support.py` | Python 3.9 stdlib-only orchestrator wrapping `scripts/blackbox_replay` without modifying any replay referee. Builds and verifies the bundle, generates a fresh ~200-file temporary git repo, launches with isolated storage/defaults/home and `RLIMIT_NOFILE=256`, supports `--window` (default) and `--headless`, runs the 5 benchmark phases, collects 1 Hz external process-tree/FD/`vm_stat`/load metrics (including `tivano-code-runtime` helper RSS/count/clean-quit checks), extracts per-sub-agent timings and failure flags, writes `summary.json` + `summary.md`, refuses `--compare` across mismatched modes, and enforces owner-commission thresholds with `--enforce`. |

## Prerequisites on the Build Host

- **Run inside the build host's logged-in GUI session** (for example, a Rex terminal window on the build host's desktop), **not** over a plain non-GUI SSH session: over plain SSH, macOS's login keychain rejects Developer ID `codesign` with `User interaction is not allowed`, and windowed rendering needs the active console display (4K display online). Nothing in the harness prompts for TTY input.
- Exactly one usable `Developer ID Application` signing identity in the unlocked login Keychain matching `DEVELOPMENT_TEAM` in `config/dev.xcconfig` (the harness rejects ad hoc, unsigned, or local-dev builds).
- System `python3` (3.9+), `xcodebuild`, `codesign`, `git`, `lsof`, `ps`, `vm_stat`, and `osascript`.
- Run from a repo checkout on the build host; all build products and run artifacts land strictly under `build.noindex/hydra-scale/` (gitignored).

## Baseline Recipe (`main` `3ad69add4` + Minimal Probe & Window Hooks Only)

Because `main` at `3ad69add4` predates `ScaleProbe.swift`, the baseline build must contain **only** the passive probe and control-replay window driver (`Tivano/App/Captures/ScaleProbe.swift` plus the two `ScaleProbe` hooks in `Tivano/App/AppDelegate.swift`), and must **not** include `ProcessLimits.raiseOpenFileLimit()` or any other optimization so baseline runs faithfully observe `RLIMIT_NOFILE=256`.

1. Create a temporary detached baseline worktree at `3ad69add4` (outside the main checkout, in a `.noindex` worktree path):

   ```sh
   git worktree add --detach ../worktrees.noindex/hydra-scale-baseline 3ad69add4
   ```

2. Apply **only** the probe files from the candidate tree into the baseline worktree (leave every other file at `3ad69add4`):

   - Copy `Tivano/App/Captures/ScaleProbe.swift` into `../worktrees.noindex/hydra-scale-baseline/Tivano/App/Captures/ScaleProbe.swift`.
   - In `../worktrees.noindex/hydra-scale-baseline/Tivano/App/AppDelegate.swift`:
     - Add `ScaleProbe.startIfRequested()` right before `CursorReclaimer.install()` inside `applicationDidFinishLaunching(_:)` (**do not** add `ProcessLimits.raiseOpenFileLimit()`).
     - Inside `if CaptureRun.isControlReplay`, wrap `_ = NSApp.setActivationPolicy(.accessory)` in `if !ScaleProbe.configureControlReplayWindow(windows: windows) { ... }`.

   Because `project.yml` uses a synced folder (`Tivano`), `Tivano.xcodeproj` picks up `ScaleProbe.swift` automatically without regenerating the Xcode project.

3. Run the windowed baseline from the candidate checkout inside the build host's GUI session (Rex terminal):

   ```sh
   python3 scripts/perf/hydra_scale_bench.py \
     --window \
     --source ../worktrees.noindex/hydra-scale-baseline \
     --label baseline-3ad69add4 \
     --run-id baseline-3ad69add4-window-r1
   ```

   Do **not** pass `--enforce` for the baseline run if you want it to exit `0` while recording baseline threshold failures in `summary.json`.

## Running the Candidate and A/B Comparison

Run the candidate working tree in `--window` mode (the default), compare against the windowed baseline summary, and enforce every owner-commission threshold:

```sh
python3 scripts/perf/hydra_scale_bench.py \
  --window \
  --source . \
  --label candidate \
  --run-id candidate-window-r1 \
  --compare build.noindex/hydra-scale/baseline-3ad69add4-window-r1/summary.json \
  --enforce
```

Useful variants:

- **Headless comparison** (backend/orchestration isolation without UI rendering; `--compare` refuses comparing a `window` run against a `headless` run or vice versa):

  ```sh
  python3 scripts/perf/hydra_scale_bench.py \
    --headless \
    --source ../worktrees.noindex/hydra-scale-baseline \
    --label baseline-3ad69add4 \
    --run-id baseline-3ad69add4-headless-r1

  python3 scripts/perf/hydra_scale_bench.py \
    --headless \
    --source . \
    --label candidate \
    --run-id candidate-headless-r1 \
    --compare build.noindex/hydra-scale/baseline-3ad69add4-headless-r1/summary.json \
    --enforce
  ```

- **Reuse a prebuilt bundle** (skips `xcodebuild`, still verifies replay markers, `TIVANO_SCALE_PROBE_OUTPUT`, `TIVANO_SCALE_WINDOW` when `--window`, and Developer ID signature):

  ```sh
  python3 scripts/perf/hydra_scale_bench.py \
    --window \
    --app "build.noindex/hydra-scale/candidate/derived/Build/Products/Debug/Tivano Dev.app" \
    --label candidate \
    --run-id candidate-window-r2 \
    --compare build.noindex/hydra-scale/baseline-3ad69add4-window-r1/summary.json \
    --enforce
  ```

- **Reprint an A/B table offline** from two existing summaries of the same mode without launching the app:

  ```sh
  python3 scripts/perf/hydra_scale_bench.py \
    --compare build.noindex/hydra-scale/baseline-3ad69add4-window-r1/summary.json \
    --candidate build.noindex/hydra-scale/candidate-window-r1/summary.json \
    --enforce
  ```

- **Override defaults**:
  - Defaults: `--window --rotate-seconds 5 --leads 12 --heads 10 --head-provider codex --rate 40 --duration 45 --tool-every 5 --tool-lines 20 --writers 0.3 --stagger-ms 250 --timeout 900 --idle-seconds 30 --settle-seconds 60 --nofile 256 --seed 42`.
  - Alternate sub-agent providers: `--head-provider claude`, `antigravity`, `kimi`, or `tivanoCode`.

## Tivano Code Mode (Bundled Pi Runtime)

Pass `--head-provider tivanoCode` to run Hydra heads over HTTP against the loopback fake OpenAI Chat Completions endpoint (`scripts/fixtures/hydra_scale/scale_openai_endpoint.py`, zero external network, zero Keychain access). Tivano Code heads always run on the bundled `tivano-code-runtime`; there is no engine switch. The harness starts the fake endpoint on `127.0.0.1` (ephemeral port), stops it on every exit path, and seeds `replay-seed.json` with:

- `byokEndpoints`: one enabled `openAIChat` endpoint (`id: "scale"`) pointing at `http://127.0.0.1:<port>/v1` with `auth: {"kind": "none"}` and model `scale-1` (`128000` context window, `16384` max output tokens).
- `hydraPairs`: `workerProvider: "tivanoCode"` and `workerModel: "scale/scale-1"` (plus `lastModels.tivanoCode = "scale/scale-1"`).
- `defaultRuntimeMode`: `"fullAccess"` (Hydra heads are also instantiated with `.fullAccess` in `AppModel.insertHydraHead`, so heads never prompt for tool approval).

Bundle verification refuses to run unless `Contents/Helpers/tivano-code-runtime` (or `TIVANO_CODE_RUNTIME`) is present and executable. The external 1 Hz monitor and `summary.json` / `summary.md` track `tivano-code-runtime` separately (peak and settled RSS, peak and settle process count, unique PIDs observed, and whether any runtime process survived clean quit before the harness's `killpg` cleanup).

```sh
python3 scripts/perf/hydra_scale_bench.py \
  --window \
  --source . \
  --label tivano-code \
  --run-id tc-window-r1 \
  --head-provider tivanoCode \
  --compare build.noindex/hydra-scale/tc-classic-window-r1/summary.json \
  --enforce
```

- **Codemode (`--tivano-code-scripts`)**: sub-agents run their shell steps as `codemode` scripts that call `tools.bash`; `summary.json` counts them as `script_calls_emitted`. The step count and output match the plain run, so the two compare directly.
- **Comparing an older summary**: a summary whose `config.tivano_code_engine` is `classic` still compares in a `--compare` run of the same mode and workload shape; the comparison table labels that baseline as `tivanoCode` (`classic`). Newer summaries record no engine field.
- **Headless**: use `--headless` instead of `--window` for the same run without a window.

## Phases and Isolation

1. **Build & verify**: compiles `-configuration Debug` with `SWIFT_OPTIMIZATION_LEVEL=-O` and `SWIFT_COMPILATION_MODE=wholemodule`, Manual Developer ID signing, hardened runtime, and secure timestamp; verifies `dev.tivano.Tivano.dev`, replay isolation markers, `TIVANO_SCALE_PROBE_OUTPUT`, `TIVANO_SCALE_WINDOW` (for `--window`), and `codesign --verify --deep --strict`.
2. **Isolation**: launches with `--control-replay <run-dir>/replay -NSAppSleepDisabled YES`, per-run `storage`, `UserDefaults` suite, `HOME`, `CFFIXED_USER_HOME`, short `/tmp/tvsc-*` control socket directory (removed on exit), zero Keychain/updater access, and pre/post host Dev canary checks via `scripts/blackbox_replay/canary.py`. In `--window` mode, `TIVANO_SCALE_WINDOW=1` opens the standard `1600 × 1000` main window with the sidebar expanded, default weather porthole enabled, and lead-thread rotation every 5 s; in `--headless` mode, `.accessory` activation runs with no window.
3. **Phase 1 — Idle (30 s)**: captures settled pre-run `phys_footprint` and external baseline before creating any leads.
4. **Phase 2 & 3 — Active (12 leads × 10 sub-agents)**: creates 12 Hydra leads in the temporary ~200-file git repo with tier `unlimited` and heads routed to `--head-provider`, prompts them staggered by 250 ms, and polls `library.json` (zero extra control RPCs while streaming) until every lead's `hydraJobs[0].ending` settles and `activeTurnID` clears (or `--timeout` expires).
5. **Phase 4 — Settle (60 s)**: zero control traffic while measuring post-run memory/FD reclamation and descendant cleanup.
6. **Phase 5 — Clean quit**: requests graceful AppKit termination (`NSRunningApplication.terminate()`), saving library state and flushing `ScaleProbe`'s final `summary` NDJSON record (with `SIGTERM`/`SIGKILL` fallback).

## Metrics and Acceptance Thresholds

All artifacts are written to `build.noindex/hydra-scale/<run-id>/` (`summary.json`, `summary.md`, `scale-probe.ndjson`, `external-monitor.ndjson`, `logs/`). `summary.json` records top-level `"mode": "window"` or `"headless"`, and `--compare` refuses to compare summaries across different modes.

| Threshold (`--enforce`) | Requirement | Source |
| --- | --- | --- |
| `no_stall_ge_100ms` | `0` main-thread dispatches `>= 100 ms` (counts every stall regardless of attribution, plus any unanswered ping at exit `< 100 ms`) | `ScaleProbe` cumulative counters |
| `main_thread_p99_under_33ms` | Main-thread enqueue-to-run `p99 < 33 ms` | `ScaleProbe` 0.5 ms fine + coarse histogram |
| `peak_footprint_le_2gb` | Peak `phys_footprint <= 2.0 GiB` | `ScaleProbe` `task_info(TASK_VM_INFO)` |
| `settled_within_300mb_of_idle` | `(settled_phys_footprint - idle_phys_footprint) <= 300.0 MiB` | Median tail of settle window minus median tail of idle window |
| `no_infra_limit_failures` | `0` sub-agent failures from infrastructure limits (`Too many open files` / `EMFILE`, HTTP `503`, worktree/start timeouts), zero crashes/timeouts, and all `leads × heads` sub-agents completed | Per-head library + persisted thread docs + CLI history + app logs |
| `admitted_start_p95_le_10s` | Admitted sub-agent start latency `p95 <= 10 s` | `first_output - admittedAt` if present; else `first_output - executionStartedAt` for queued heads (`queuedAt` set), or `first_output - createdAt` for immediately-admitted heads |
| `probe_telemetry_present` & `host_canary_clean` | Valid `scale-probe.ndjson` and unchanged real-home Dev canaries | Harness invariants |

Additional diagnostic metrics recorded in `summary.json` and `summary.md`:
- `ScaleProbe` NDJSON (`scale-probe.ndjson`):
  - `header`: `started_at_unix`, `rlimit_nofile_soft`, `rlimit_nofile_hard` (proves baseline stayed at 256 while candidate raised it via `ProcessLimits.raiseOpenFileLimit()`), `windowed`, and `rotate_seconds`.
  - Each 1 Hz `sample` and the final `summary` record (flushing pending tail events at quit): `stalls` (`[{"sent_ms", "latency_ms"}]` for completed pings `>= 33 ms`, offset from the probe's monotonic start), `stalls_dropped` (when the 64-entry per-sample cap fills), `rotations_ms` (`[Double]` offsets recorded when `selectNextLeadThread` actually calls `model.openThread`), and `rotations_dropped` (16-entry per-sample cap).
- `ScaleProbe` summary (`scale_probe` in `summary.json`, informational only):
  - Per-phase (`idle`, `active`, `settle`) latency quantiles (`p50`, `p95`, `p99`, `max`) and stall counts (`>= 16, 33, 50, 100, 250, 1000 ms`).
  - `switch_attribution_seconds` (`1.0` s), `rotation_count`, and `stalls_dropped`.
  - `stall_attribution`: per phase (`overall`, `idle`, `active`, `settle`, `other`) and per class (`switch`, `background`), counts at `ge_33_ms`, `ge_50_ms`, `ge_100_ms`, and `max_ms`. Rendered as a small table in `summary.md` and inline in the latency section of `--compare` A/B tables. Older probe files lacking stall/rotation fields still analyze cleanly with empty event lists.
  - `top_stalls`: up to the 20 largest stalls, each with `ts_unix` (derived from `started_at_unix + sent_ms / 1000`), `phase`, `class`, `latency_ms`, and `since_rotation_ms` (`null` when no prior rotation occurred).
- External 1 Hz monitor: process tree count and summed RSS under the app PID, `lsof` open FD count, `vm_stat` free and reclaimable memory, and 1m/5m/15m load averages.
- Per-sub-agent table: `delegated_unix`, `created_unix`, `queued_unix`, `execution_started_unix`, `first_output_unix`, `finished_unix`, `landing_started_unix`, `landing_finished_unix`, `landed`, `landed_files`, `status`, failure texts, and explicit flags for `Too many open files`, HTTP `503`, and `timeout`.

## Caveats

- **Windowed vs. headless mode**: `--window` (default) exercises SwiftUI/AppKit rendering of the `1600 × 1000` main window, expanded sidebar rows, streaming lead timeline, sub-agent cards/panels, and sidebar weather porthole while rotating across active leads every 5 s. `--headless` disables the window (`.accessory`) to isolate non-UI runtime costs. Never compare a `window` summary against a `headless` summary (`--compare` enforces this).
- **Display & foreground session**: windowed runs must execute inside an active logged-in GUI session with a display online (e.g. Rex terminal on the build host) so the window is un-occluded, display-linked animations run, and the login keychain allows Developer ID signing.
- **Synthetic provider load**: fake providers emit deterministic word deltas and periodic tool outputs without real model inference latency or external network I/O; absolute wall-clock active time is dominated by `--duration`, worktree operations, and local IPC rather than upstream LLM latency.
- **Single in-flight main-thread ping**: `ScaleProbe` dispatches a new 5 ms ping only when the previous ping has completed (matching `HangWatchdog`). A single 200 ms freeze therefore records one 200 ms stall rather than 40 queued closures; if the app terminates mid-freeze, the in-flight elapsed time is recorded in `unanswered_ping_ms`.
- **1 s switch-attribution window (informational only)**: `analyze_scale_probe` classifies each recorded stall (`>= 33 ms`) as `switch` when its ping send time falls within `SWITCH_ATTRIBUTION_SECONDS = 1.0` after any recorded lead-rotation `openThread` call, and as `background` otherwise, to distinguish thread-switch render cost from ongoing sub-agent load. This breakdown is purely diagnostic and never weakens `no_stall_ge_100ms`, which continues to count every stall.
- **Whole-second timeline timestamp resolution**: persisted timeline item dates in `threads/<id>.json` and turn shards use whole-second ISO-8601 resolution, so start-latency metrics derived from `first_output_unix` (`admitted_start_latency`, `created_to_first_output_latency`, `execution_to_first_output_latency`, `delegated_to_first_output_latency`) are whole-second values. That granularity is well within the `<= 10 s` p95 admitted-start acceptance threshold.
- **`RLIMIT_NOFILE=256` realism**: passing `--nofile 256` before `exec` reproduces macOS LaunchServices' default soft FD limit; `ScaleProbe`'s header logs the actual soft/hard limits observed right after `ProcessLimits.raiseOpenFileLimit()` (or 256 on baseline).
- **Temporary control socket path**: macOS caps Unix domain socket paths at 104 bytes; `hydra_scale_bench.py` places only the transient `control.sock` directory under `/tmp/tvsc-*` and removes it on exit, keeping all persistent benchmark outputs inside `build.noindex/hydra-scale/`.
- **Host cleanliness**: avoid heavy concurrent jobs during measurement, and remove temporary baseline worktrees with `git worktree remove` once the A/B cycle finishes.
