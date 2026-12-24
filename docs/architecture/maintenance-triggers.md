# Maintenance-mode triggers

Tivano is in maintenance mode following the 2026-11 hardening campaign. Do not start proactive structural refactors, package splits, or speculative runtime rewrites. Structural work requires either a quantitative trigger below to fire or an explicit owner commission.

## 2026-11 hardening baseline

- **Campaign range**: `3.0.45-dev` through `3.0.61-dev` (commits `7d5752cf3`–`f256a1d5a`), following the `3.0.41` rendering fix.
- **Black-box replay coverage**: `scripts/blackbox_replay_checks.py` exercises five providers (Claude, Antigravity, pi, Kimi, Codex) across normal completion, mid-turn interrupt, hard kill + recovery, and resume validation, each with a mandatory-failing negative control (~98% real-usage coverage, up from ~4% main chats / ~15% sub-agents).
- **Governance and fix ledger**: `Fix-Class` commit trailers and monthly bucket/hotspot tracking live in `AGENTS.md` and `scripts/fix_ledger.py`.
- **Hot/cold library split**: Routine saves on a Release-scale library dropped from 11.1 MB to 3.1 MB (−72%) via `library.json` + `library-cold.json` (`LibraryPartitionStore.swift`), with regression coverage in `scripts/library_split_checks.py`.
- **ACP consolidation**: Shared `ACPSession.swift` core dropped from 2,456 to 2,238 lines, hardcoded vendor-name lines dropped from 88 to 64, multi-provider flags moved to `ACPCapabilities.swift`, and Antigravity moved to `ACPSession+Antigravity.swift`.
- **Deferred by rule**: Hydra dispatch extraction was skipped because the fix ledger recorded 1 Hydra `lifecycle` fix in October and 0 in November (below the `>= 3/month` threshold). `ThreadRuntime.swift` shrank by 22 lines without a speculative split.
- **Rendering baseline**: After `3.0.41`, owner-host validation over ~9 hours and 99 chat switches recorded 0 `HostNestingSentinel`, `Cycle detected`, `reentrantly`, and `TextDisplayAudit` faults.

## Owner commission: sub-agent scale (2026-12-13)

The owner commissioned structural work so that a dozen conversations can run about 100–150 sub-agents at once and stay smooth. Mac comes first. Windows gets no shared kernel and no Rust rewrite. Refactoring is a means, judged only by measured results.

- **Target**: build host (Thor, 32 GB) running an optimized isolated Dev build with offline fake providers, 12 leads × 10 sub-agents. Acceptance thresholds:
  - No main-thread stall of 100 ms or more.
  - Main-thread latency p99 under 33 ms.
  - Tivano's own peak memory footprint at most 2 GB, and back within 300 MB of the pre-run idle footprint once the sub-agents finish.
  - No sub-agent fails because of an infrastructure limit: open files, proxy connections, worktree timeouts.
  - Admitted sub-agents start within 10 s at p95.
  - Every change is measured against the `main` baseline (`3ad69add4`) with `scripts/perf/hydra_scale_bench.py`.
- **Approved scope**: global sub-agent admission budget and a raised file-descriptor limit; event-stream coalescing; incremental lifecycle bookkeeping and eviction of finished sub-agents; group commit and single-encode library saves; process and MCP sharing where a provider's protocol allows it; worktree and landing throughput.
- **Storage format**: the owner accepts forward-only changes. Sub-agent reports move out of `library.json` and `library-cold.json` into a side store. Downgrades stay unsupported.
- **Still gated**: per-row SQLite for thread metadata stays behind the SQLite trigger below, re-measured after reports leave the library files. The background daemon stays rejected.

## Owner commission: native logic tests and parallel verification (2026-12-24)

With `scripts/*_checks.py` having grown past 150 scripts (~6.3 MB Python, mostly cold per-check `swiftc` compiles), the owner commissioned a long-term test-pipeline upgrade while preserving the single-target production app layout:

- **No production file moves or Swift Package module split**: `Tivano` stays one app target with four-layer boundary enforcement (`scripts/layer_boundary_checks.py`), keeping `main -> beta` merges free of directory-move churn.
- **Hostless Swift Testing target (`TivanoLogicTests`)**: `project.yml` defines a Developer-ID-signed, hostless unit-test target compiling `Tivano/Core`, `Tivano/Services`, and `Tests/TivanoLogicTests/` in one incremental module (run via `scripts/tivano_logic_tests.py` and wired into `scripts/verify.py`), without building or launching `Tivano.app`.
- **Parallel fast checks + locked per-slot module caches**: `scripts/verify.py` runs independent fast checks in a bounded worker pool (`--check-workers`, default 2 under utility QoS / up to 4 at full speed, `1` for serial) with `flock`-locked persistent per-slot Swift module caches wiped on timeout/signal interruption.
- **New-test & migration rule**: all new `Core`/`Services` logic regression tests go into `Tests/TivanoLogicTests/` (strictly isolated from real Keychain, `UserDefaults.standard`, network, and user data). Remaining Python `swiftc` checks migrate incrementally with parity and negative-control proof before retirement.

## Trigger summary

| Area | Trigger to act | Evidence required | Default stance |
| --- | --- | --- | --- |
| Rendering | Owner-host repro + negative control | Failing control reproduces signature; new code drives it to 0 on owner host | Hold; preserve invariants |
| `ThreadRuntime` panel split | New per-thread panel, or `>= 3/month` `ThreadRuntime` `lifecycle` fixes | Product spec or `scripts/fix_ledger.py` monthly count | Hold; keep net-zero lines |
| Hydra dispatch extraction | `>= 3/month` Hydra `lifecycle` fixes | `scripts/fix_ledger.py` monthly count (Oct: 1, Nov: 0) | Hold; skipped in 2026-11 |
| SQLite and lazy loading | Hot `library.json` > 10 MB, startup decode > 300 ms, or single-save encode > 250 ms | Real-library measurement, not synthetic estimates | Hold; stay on partitioned JSON |
| Background daemon | Explicit product requirement for live sessions surviving app restarts | Written owner/product requirement | Hold; keep in-process |
| MiniMax Code and DSH | Next bug fix touching either provider | Offline fake peer + failing negative control first | Hold; fold on next touch |

## Trigger rules

### Rendering

Only change rendering or layout architecture when a bug reproduces on the owner host and has a paired negative control: a control run that reproduces the failure signature and a candidate implementation that drives it to zero. Thor rarely reproduces input-method or focus reentrancy and passing on Thor alone is not acceptance evidence.

Every change to timeline rendering, text views, embedded SwiftUI hosts, `NSTextView` subclasses, or window layout must preserve `docs/performance/render-path-invariants.md`. Removing any historical defensive layer listed there requires A/B validation against a reproducing fixture and owner-host logs.

### ThreadRuntime panel split

Do not split `ThreadRuntime.swift` preemptively. Extract per-thread panel state or sub-controllers only when either:

- A new per-thread panel is being added, or
- `python3 scripts/fix_ledger.py` shows `>= 3` `lifecycle` fixes per month attributed to `ThreadRuntime.swift`.

Until a trigger fires, keep `ThreadRuntime.swift` at net-zero or shrinking lines per `AGENTS.md` by placing new helpers in dedicated files or extensions.

### Hydra dispatch extraction

Extract Hydra dispatch and coordination logic only when `python3 scripts/fix_ledger.py` records `>= 3` `lifecycle` fixes per month attributed to Hydra.

During the 2026-11 campaign, Hydra `lifecycle` counts were 1 in October and 0 in November, so extraction was intentionally skipped. Do not revisit it on code aesthetics alone.

### SQLite and lazy loading

Keep the hot/cold JSON partition (`library.json` + `library-cold.json`) until real-library measurements breach at least one of:

- Hot `library.json` size `> 10 MB`
- Real-library startup decode `> 300 ms`
- Single-save encode `> 250 ms`

Measure against a real Release-scale library copy rather than synthetic assumptions. Until a threshold is crossed, any change to library load, partition, or recovery paths (`Storage.loadLibraryRecovering`, `Storage.recoverLibraryElements`, or `LibraryPartitionStore.swift`) must add or extend a `scripts/library_split_checks.py` case in the same commit.

### Background daemon

Do not move provider runtimes or sessions into a separate background daemon unless there is an explicit product requirement for live sessions to survive Tivano app restarts. Without that requirement, a daemon adds IPC, crash-recovery, signing, and permission surface without user benefit.

### MiniMax Code and DSH policy

Do not open a standalone cleanup pass for MiniMax Code or DSH. The next time a bug fix touches either provider:

1. Add an offline fake-peer test case with a failing negative control before changing behavior.
2. Fold shared protocol quirks into `Tivano/Services/Providers/ACPCapabilities.swift` and move vendor-specific code into `ACPSession+<Vendor>.swift` rather than adding hardcoded vendor-name branches to `ACPSession.swift`.

## Rejected proposals

Do not re-propose any item below unless you can state what fundamentally changed since 2026-11:

- **`RuntimePhase` state-machine pilot**: Rejected because introducing a unified phase machine changes observable transition, interrupt, and cancellation behavior across active providers without addressing a measured failure class.
- **Swift Package split**: Rejected because the single-target layout and four-layer boundary rules (`Core`, `Services`, `UI`, `App`) enforced by `scripts/layer_boundary_checks.py` already maintain separation; splitting into Swift Packages adds build, resource, signing, and verification overhead without improving reliability.
- **Arbitrary per-file line-count targets**: Rejected because mechanical line caps encourage artificial file splitting that scatters invariants and hurts readability. Use the hotspot non-growth rule in `AGENTS.md` together with `Fix-Class` ledger trends instead.

## Checking triggers

Run `python3 scripts/fix_ledger.py` for monthly `Fix-Class` bucket and hotspot counts, and measure storage or rendering figures against real owner-host data before proposing structural work. When a trigger fires and the owner approves a threshold change, update this document in the same commit.
