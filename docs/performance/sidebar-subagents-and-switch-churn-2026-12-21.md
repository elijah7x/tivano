# Sidebar sub-agent idle recalc and thread-switch churn (2026-12-21)

Field symptom on the owner host (Release 3.4.2, build 93): clicking sidebar conversations while several threads ran concurrently still felt stuttery, and spawning/finishing sub-agents visibly inserted and removed a bottom status line under the parent row.

## Field baseline (owner host, 24 h `SwitchLatency` + live `sample`)

- **157 switches**:
  - `cached` (n=125): blocked median `123 ms` (p90 `210 ms`, max `563 ms`), 1 s busy median `487 ms` (p90 `709 ms`), `15` width stack rebuilds (all `(width, rows max 1..50)`).
  - Cached switches with 0 rebuilds scaled with concurrent running chats: `1–2` running `93 / 407 ms` (blocked / 1 s busy), `3–5` running `121 / 445 ms`, `6+` running `147 / 637 ms` (p90 `808 ms`).
  - `made` (n=32): blocked median `276 ms` (p90 `611 ms`, max `773 ms`), 1 s busy median `752 ms`.
  - Unvisited heavy neighbor repeatedly prebuilt and evicted (`5` times in 34 min, `273–435 ms` synchronous `layoutSubtreeIfNeeded` per prebuild).
- **Click-to-focus breakdown** on cached switches (`22:58` trace): `66–87 ms` elapsed between `ThreadColumns.show` (`0.4–0.7 ms`) and `TUINSCursorUIController activate:` (`26–66 ms`), followed by `256–354 ms` of busy main-thread work in the remainder of the 1 s window.
- **Root causes found**:
  1. `HostedChatColumn.body` still read `state.isShown` and flipped `HostedEnvironment`'s `WindowLiveResize` environment object on every cached switch (both outgoing and incoming columns), and `ThreadColumns.Coordinator.show` wrote `state.paneSize` and `state.initialFrame` unconditionally (`@Observable` mutations even when unchanged).
  2. `RootView.body` observed `model.selectedThreadID` directly, and `AppCommands.body` called `model.runtime(for:)` in `.disabled(...)` predicates.
  3. `ComposerView`'s `ColumnVisibilityReaction` ran `controller.focus()` synchronously inside the SwiftUI reveal transaction, stalling frame 1 behind IMK XPC activation.
  4. Hidden cached columns continued 1 Hz offscreen streaming flushes (`offscreenFlushMilliseconds = 1000`), turn-end `warmMarkdown()` / `scheduleBottomSnap()`, and hidden `HydraPanel` finish-sweep holds.
  5. `ThreadColumns.prebuild` repeatedly rebuilt evicted unvisited columns.
  6. Sidebar auto-inserted/removed `HelperStubRow` / `HeadCardsRow` via `parentsWithRunningHeads`, animated the `LazyVStack` on `model.threadCount`, rebuilt placements on Hydra head `isInPanel` clears, and bumped `PlacementCache` on every head spawned under a folded parent.

## Changes

- **Sidebar sub-agent UI & zero-recalc** (`SidebarView.swift`, `AppModel.swift`, `Localizable.xcstrings`, guarded by `sidebar_performance_checks`):
  - Removed `HelperStubRow` / `HelperStubFace` / `.helperStub` and their 14 exclusive localization keys; folded parents render no default second row.
  - Decoupled sidebar helper visibility from `parentsWithRunningHeads` (`CurrentFocus` retention and `AppModel` bookkeeping preserved). Expanding/collapsing sub-agent `HeadCardsRow` is strictly user-driven via the parent row's hover-only fold chevron (and `HelperConnector` when expanded), with no automatic expand or collapse on sub-agent start/finish.
  - Replaced `LazyVStack` `.animation(..., value: model.threadCount)` with visible `items.count`, moved `isInPanel` comparison in `AppModel.placementChanged` after `if thread.isHydraHead { return false }`, and tracked `foldedParentsWithHeads` in `PlacementCache` so 2nd..Nth sub-agents spawned under a folded parent leave `PlacementCache` generation unchanged (search still builds un-elided helpers directly).
- **Switch-path & hidden-column churn** (`WindowManager.swift`, `RootView.swift`, `FloatingOrbPodView.swift`, `AppCommands.swift`, `ComposerView.swift`, `ThreadRuntime.swift`, `ThreadTimeline.swift`, `HydraPanel.swift`, guarded by `switch_column_checks`):
  - Added per-column `WindowLiveResize(forwardingTo:)` proxy with guarded `syncMirroredState` and `setActiveColumnProxy(_:)`; removed `isLayoutActive` / `inactiveResize` from `HostedEnvironment`, removed `state.isShown` read from `HostedChatColumn.body`, and guarded `state.paneSize` / `state.initialFrame` writes with `!=`.
  - Added `prebuiltUnvisited` / `evictedUnvisitedPrebuilds` to stop thrashing unvisited heavy columns in `prebuild`.
  - Isolated `RootSelectionReaction` from `RootView.body` and switched `AppCommands` `.disabled(...)` checks to `existingRuntime`.
  - Deferred `ComposerView` reveal focus to `DispatchQueue.main.async` while keeping `columnVisibility.isShown` and `columnVisibility.ownsKeyboard(controller)` guards intact.
  - Raised `ThreadRuntime.offscreenFlushMilliseconds` from `1000` to `5000`, gated `ThreadTimeline` turn-end `warmMarkdown()` / `scheduleBottomSnap()` / refresh on `columnVisibility.isShown`, and gated `HydraPanel.handleStageChange` on `columnVisibility.isShown`.

## Local A/B measurement

Owner host, windowed Hydra scale harness (`8` leads × `5` Codex sub-agents, `25 s` duration, `1.5 s` lead rotation, `5 s` idle, `20 s` settle, `-O -wmo` Developer-ID-signed isolated `Tivano Dev.app`, alternating A1 → B1 → A2 → B2 against detached baseline `9fee1e9e8`; note high ambient 1m load ~44–53 during runs):

| Metric | Baseline r1 / r2 | Candidate r1 / r2 | Delta (r1 / r2) |
| --- | ---: | ---: | ---: |
| Main-thread p99 | 50.51 / 50.75 ms | 44.11 / 48.48 ms | −12.7% / −4.5% |
| Stalls ≥ 50 ms (overall) | 127 / 123 | 100 / 112 | −21.3% / −8.9% |
| Stalls ≥ 100 ms (overall) | 36 / 46 | 29 / 39 | −19.4% / −15.2% |
| Switch-attributed stalls ≥ 50 ms | 98 / 101 | 72 / 85 | −26.5% / −15.8% |
| Switch-attributed stalls ≥ 100 ms | 26 / 38 | 23 / 25 | −11.5% / −34.2% |
| Cached switch 1 s busy median (`SwitchLatency`) | 293 / 289 ms | 271.5 / 273 ms | −7.3% / −5.5% |
| Cached running 1 s busy median (`SwitchLatency`) | 426 / 324 ms | 369 / 312.5 ms | −13.4% / −3.5% |
| Active phase wall time (40/40 completed) | 62.59 / 62.39 s | 57.03 / 56.96 s | −8.9% / −8.7% |

- `SwitchLatency` cached `blocked` median stayed within load noise (`87 / 108 ms` baseline vs `105 / 109 ms` candidate under 1m load 44–53).
- A 15 s 1 ms `sample` of the candidate during active 1 s rotations showed `SidebarView` at `0.6%`, `ChatView.body` at `0.14%`, and `HydraPanel.body` at `0.2%` of main-thread busy time; remaining busy share is generic SwiftUI `FrameHostingView.layout` (`16.2%`), `LayoutEngine` (`10.2%`), `IMKInputSession` (`6.2%`), `CodexSession`/`SessionEventQueue` (`5.3%`), and `HydraProgressBar`/`HydraButton` (`4.0%`).
- Visual verification of the hover-only sidebar sub-agent chevron and expanded head cards in a running app is still pending owner inspection.
