# Interaction slowdown with many sub-agents (2026-12-14)

The owner reported that almost every interaction felt slower with about a dozen leads and their sub-agents open: scrolling the sidebar, opening any chat, typing in a new chat, and opening Settings. Activity Monitor showed CPU and memory far from full.

This round measured the running Release first, reproduced the field symptom on Thor with the windowed Hydra scale harness, then fixed what the evidence pointed at. Two A/B rounds were run on Thor.

## Why it lags while CPU and memory look idle

- **The cost is per interaction, not continuous.** In the owner's running Release (3.2.3, build 83), the main thread was 97% idle between interactions. A switch blocks it for 100–600 ms at once. Activity Monitor averages over seconds, so a few hundred milliseconds of one blocked core hardly moves the CPU column.
- **Part of the blocked time is waiting, not computing.** In the Thor switch profile, about 18% of the main thread's busy time was a synchronous XPC wait for the input method process (`IMKInputSessionXPCInvocation_Modern invocationAwaitXPCReply`). Thor runs the same third-party Chinese input method as the owner host. That time is billed to no process's CPU.
- **Compositing is billed elsewhere.** Glass, blur, shadows and masks are composited by WindowServer, and that work appears under WindowServer in Activity Monitor, not under Tivano.
- **Load amplifies per-interaction cost.** On the owner host, cached-column switches with no stack rebuild blocked for a median of 122 ms (p90 253 ms, n=92) while local builds ran, against 76 ms (p90 131 ms, n=56) when they were quiet. Other apps do a few milliseconds of work per interaction, so 1.5–2× slower is invisible there. Tivano does 100–500 ms per switch, so the same slowdown becomes visible. Sub-agent CLI processes add to that load.

## Field evidence (owner host, before the change)

`SwitchLatency` Release logs from the same day:

| Cached-column switch | Blocked median | Blocked p90 |
| --- | --- | --- |
| With a remeasure stack rebuild (78 of 215) | 192–222 ms | 545–609 ms |
| Without a rebuild | 86–92 ms | — |

The preview.43 baseline in this manual was 49 ms blocked / 103 ms busy (different load).

## Regression found: hidden columns rebuilt on reveal

`15e03374f` gated the row-geometry remeasure on `widthLayout.hasBeenShown` but missed the `.onChange(of: outlineIDs)` path. A hidden retained column that received a new row while hidden set `needsRemeasure`. Revealing it then ran `invalidateMeasurements`, which rebuilt the whole stack (`stackGeneration`) even though neither width nor fonts had changed. History: `d31e093b3` (v2.0.0) pinned the hidden width; `3a60b4b39` (v1.2.6) introduced the full invalidate.

Fix (`ThreadTimeline.swift`):
- `outlineIDs` sets `needsRemeasure` only when the column has been shown.
- A remeasure-only reveal with a valid anchor and finite frames takes a light path. It keeps the reader anchor, updates the mounted window and asks for one measurement pass, without rebuilding the stack.
- Width and font changes still rebuild as before.

Guarded by the `timeline_performance_checks` case "cached-column reveal skips full stack rebuild on remeasure-only and guards outlineIDs with hasBeenShown".

## Other changes

| Area | Change | Guard |
| --- | --- | --- |
| Return to front | `FrontMonitor` (now in `FrontMonitor.swift`) delivers to weak per-window subscribers registered by each timeline's scroll probe, instead of every timeline observing one global `revision`. Popovers, tooltips, menus and windows without timelines no longer invalidate anything. | `timeline_performance_checks` "return-to-front routes per window…" |
| Sidebar head cards | `HeadCardsRow` and the new `HeadAvatarTile` are `Equatable` leaves. Each tile reads only its own thread and runtime. Width is seeded from the sidebar width, so there is no first-pass zero width. The scrolling flag is an `ObservedValue`, and the placement cache is keyed by a `UInt64` generation. `ProjectRow` and `HelperStubRow` are `.equatable()`. | `sidebar_performance_checks` |
| Breathing ring | `HydraBreathRingView.configure` returns before opening a `CATransaction` when nothing changed. | `sidebar_performance_checks` |
| Working helpers | `hasWorkingHelpers` walks `childIDs(of:)` and existing runtimes instead of materializing every sub-agent thread with `children(of:)`. | `sidebar_performance_checks` |
| Composer warm-up | `warmSession` asks `AppModel.warmupWaitsForWorkspace` (`AppModel+WarmupDeferral.swift`), which keeps the last "wait" answer for up to 1 s while the thread and its workspace inputs are unchanged. `isLocalCheckoutBusy` only looks at runtimes using a workspace, with per-call path caching. `accentNSColor` is cached and invalidated on theme and appearance changes. | `composer_warm_checks` |
| Settings | The Codex voice catalog is kept for the process lifetime and reused on an unchanged fingerprint, and the first load is deferred by 180 ms. The audio cache is cleared on memory pressure. The Sub-agent Modes table uses card-level width instead of one `GeometryReader` per row, `ObservedValue` hover leaves, and a scroll-geometry probe only while a row is pending scroll. | `settings_performance_checks` |
| Hydra reports and minimap | `HydraReportRow` caches digest and outcomes by exact text in a bounded shared `RecentCache`. The minimap caches entries by a text fingerprint, with prefix-only previews. `HydraReportNotes.parse` has an exact-key parse cache. Large reports (>4 KB) are pre-parsed off the main actor before `finishHydraHead`. | `stream_parse_checks` |
| Field symbolication | `package_local.sh` and `release.sh` keep the `.dSYM` bundles under `private-artifacts/dsyms/<channel>/<version>-b<build>-<UUID>/`, so field `sample` output can be symbolicated with `atos`. | — |

## Thor measurements

Windowed harness: 12 leads × 10 sub-agents, Developer ID signed `-O -wmo` Debug builds. Runs were gated on no compiler processes and load1 < 5. Thor's ambient load was 3–5, from WindowServer and a browser playing video.

### Round 1 (A = `867501ddb`, B = A + timeline reveal + sidebar + working helpers)

| Run | Switch-attributed stalls ≥100 ms | Cached switches: blocked median | Busy median | Stack rebuilds |
| --- | --- | --- | --- | --- |
| A r1 | 8 | 108 ms | 308 ms | 7 |
| B r1 | 4 | 85 ms | 276.5 ms | 0 |
| A r2 | 7 | 94 ms | 278 ms | 6 |
| B r2 | 7 | 97 ms | 292.5 ms | 0 |

Stack rebuilds went to zero as designed. Blocked and busy medians are within noise in the harness, because harness lead timelines are tiny (3 rows at most), so a rebuild there costs little. The field benefit depends on the owner's long timelines and is still to be confirmed from the field logs.

In the active-phase profile, sidebar frames fell from 1.5–1.7% to 0.4–0.8% of main-thread busy time, and `hasWorkingHelpers` fell from 0.4–1.1% to 0.1%.

### Switch-isolated profile (rotation every 1 s, sampled in the settle phase)

Share of main-thread busy time, baseline A:

| Frame | Share |
| --- | --- |
| `FrameHostingView.layout` (SwiftUI graph update and render) | ~16% |
| Input method XPC wait (all callers) | ~18% |
| `LinkTextView.init` deferred `isEditable = false` → `updateInputContexts` | 8.3% |
| `HydraReportRow.body` → digest parse and `reportOutcomes` split | ~7.5% |
| `HydraReportDigest.parse` + `withoutTrailingFlags` | ~6% |
| `ComposerScrollView.tile` → `updateTrackingAreas` → `invalidateCharacterCoordinates` | 1.8–3.3% |

### Input method activation is paid once per focus change (diagnostic C)

Diagnostic build C removed `LinkTextView`'s deferred `isEditable = false`, for measurement only, never to ship. The input-method sync total stayed the same: 1284 samples (A), 1391 (B), 1403 (C). The cost moved to AppKit's own `_NSPostActiveFirstResponderChanged` path, which went from 591 to 1217 samples. Whichever call syncs first after the composer takes focus pays the activation. `setEditable:`, AppKit's deferred focus post and the composer's tracking-area update are only different payers of the same activation. The deferred `isEditable = false` stays, as required by `render-path-invariants.md`.

The system log shows the activations directly (`TUINSCursorUIController activate:` → "Create CursorUIViewService"):
- A cached-column switch activates the input method once.
- A recycled-column switch activated it twice, 40–130 ms apart (fixed below, see [Recycled-column focus](#recycled-column-focus-fixed-after-the-round)).

Each activation is a synchronous XPC round trip to the input method process. The wait spins a nested run loop on the main thread, and also creates the text-cursor indicator's remote view service. On Thor, with the same third-party pinyin input method as the owner host, this came to about 25–35 ms per switch.

### Round 2 (D = A + all changes above)

Switch-isolated profile, same protocol (1 s rotation, 40 s sample in the settle phase):

| Build | Main thread busy | Cached: blocked median (n) | Recycled: blocked median (n) | Stack rebuilds |
| --- | --- | --- | --- | --- |
| A | 34.9% | 102 ms (17) | 243.5 ms (124) | 14 |
| B | 34.9% | 90.5 ms (16) | 264 ms (125) | 0 |
| C (diagnostic) | 36.1% | 104.5 ms (16) | 269 ms (124) | 0 |
| D | 31.8% | 89 ms (18) | 258 ms (123) | 0 |

- Report parsing on the switch path fell from about 13.5% of busy time (digest parse, `reportOutcomes` split, flag stripping) to a 1.7% cache lookup.
- Main-thread busy time while switching fell by about a tenth.
- Blocked medians stayed within noise. What remains on the switch path is SwiftUI graph update and render under `FrameHostingView.layout` (about 18%) and the input-method activation (11% in D, through whichever caller syncs first).

D was built before two follow-ups that leave behaviour unchanged. `FrontMonitor` moved into `FrontMonitor.swift`. The warm-up memo moved into `AppModel+WarmupDeferral.swift` and keeps one answer for the chat being typed in, instead of one per runtime. Both keep the hotspot files from growing. `ThreadTimeline.swift` is at 6350 lines against 6449 at the base. `ThreadRuntime.swift` changes only two lines in place; merged with current `main`, it lands at main's 6184, which `thread_cue_checks` enforces.

Full windowed runs, alternating A, D, A, D (5 s rotation, all heads streaming), with round 1 for comparison:

| Run | Stalls ≥100 ms, all | Background (streaming) ≥100 ms | Switch-attributed ≥100 ms | Cached: blocked / busy median | Stack rebuilds |
| --- | --- | --- | --- | --- | --- |
| A r1 | 22 | 14 | 8 | 108 / 308 ms | 7 |
| A r2 | 21 | 14 | 7 | 94 / 278 ms | 6 |
| A r3 | 25 | 18 | 7 | 104 / 290 ms | 6 |
| B r1 | 16 | 12 | 4 | 85 / 276.5 ms | 0 |
| B r2 | 23 | 16 | 7 | 97 / 292.5 ms | 0 |
| D r1 | 17 | 9 | 8 | 100 / 306 ms | 0 |
| D r2 | 14 | 8 | 6 | 101 / 299 ms | 0 |

- Background stalls of 100 ms or more, the ones a reader feels while sub-agents stream, fell from 14–18 per run (A) to 8–9 (D). The ranges do not overlap. With only two or three runs a side, read this as a likely reduction of about 40%, not a precise number. B, which lacks the round-2 parse caches, stayed at 12–16.
- Switch-attributed stalls and cached-switch medians stayed within noise, as in round 1.

### Recycled-column focus (fixed after the round)

A recycled column (`ThreadColumns.Coordinator.recycle`) is the oldest hidden column, reused for a chat that has none once eight are kept. It took the keyboard twice per switch, paying the input-method activation twice. Diagnostic builds that log the composer's controller, text view and thread at `makeNSView`, appear, disappear and the reveal reaction showed why (12 leads, 1 s rotation, about 56 recycles per run):

1. **The whole column item is rebuilt, not only the timeline.** In `ChatView`'s `VStack`, the timeline's `.id(runtime.threadID)` becomes the identity of the whole stack item, so the modifiers applied after it (the chat box inset, the chrome row and panel overlays) are rebuilt for the new thread. An offline SwiftUI test reproduced it: `.id` inside a `VStack` rebuilds `safeAreaInset` and `overlay` content; the same `.id` outside a `VStack`, or wrapped in a `ZStack`, does not. Only a recycled column's runtime ever changes, so cached switches never hit this. The identity was left as it is: keeping the chat box across threads would carry its undo stack and view state into another chat.
2. **The outgoing box is updated with the new thread before it goes.** In the update that shows the column, SwiftUI builds the new composer (`makeNSView`, new controller), then hands the old composer the new thread, runs its reveal reaction (which took the keyboard), and only then removes it. Then the new composer's `makeNSView` task took the keyboard again, 70–120 ms later. The new composer was always built before the outgoing reaction ran (56 of 56).

A first fix keyed the reveal focus to the column's thread. It did not hold, because of point 2: the outgoing box already had the new thread. The kept fix keys it to the newest box instead. `ChatColumnVisibility` keeps a weak, unobserved keyboard owner. `ComposerTextView.makeNSView` claims it for boxes that take focus on appear (never `updateNSView`, which runs once more on the outgoing box, and never the shared `alwaysShown`), and the reveal reaction focuses only the owner. Guarded by `column_focus_checks`.

Same diagnostic tree on Thor, three runs without the owner fix (the thread-keyed attempt behaves like none) against two with it:

| Run | Recycled switches with one activation | Recycled: blocked / busy median | Cached: blocked median | Made: blocked median | Stalls ≥100 ms, whole run |
| --- | --- | --- | --- | --- | --- |
| No fix | 3 of 56 | 226.5 / 322.5 ms | 85 ms | 153 ms | 61 |
| Thread-keyed | 4 of 56 | 222.5 / 303.5 ms | 94.5 ms | 162 ms | 60 |
| Thread-keyed, identity logging | 2 of 55 | 192 / 273 ms | 80.5 ms | 150 ms | 62 |
| Owner r1 | 56 of 56 | 135 / 231 ms | 79 ms | 146 ms | 26 |
| Owner r2 | 56 of 56 | 153.5 / 246.5 ms | 92 ms | 147 ms | 32 |

Recycled switches went from two focus changes to one, and their blocked median fell by about 40–90 ms. Cached and made switches stayed within noise. That is more than one activation's 25–35 ms, and the whole-run stall count roughly halved as well; the rest of the difference was not profiled. With two runs a side, read the size as indicative. On the owner host recycled switches were 9 of 306 in 18 hours, so the field effect is small; it grows with more chats in rotation than the eight kept columns.

## What is left, and what was not done

- **Input method activation per focus change** is a system cost: an XPC round trip to the input method on the main thread. Only fewer focus changes avoid it. After the recycled-column fix above, every switch kind pays one.
- **SwiftUI graph update and render on reveal** (`FrameHostingView.layout`, about 16–18% of busy time while switching) is generic. The profile gives no single Tivano frame under it to fix.
- **Field confirmation of the reveal fix** needs the owner's own long timelines. After installing a build with this change, compare `SwitchLatency` lines with `stack rebuilds` against this round's field table.
- Not visually checked in a running app: the Sub-agent Modes routing table (card-level width) and the sidebar head cards (seeded width). Both were reviewed in code only.
