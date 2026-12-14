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
- A recycled-column switch activates it twice, 40–130 ms apart.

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

## What is left, and what was not done

- **Input method activation per focus change** is a system cost: an XPC round trip to the input method on the main thread. Only fewer focus changes would avoid it. The one avoidable case is the recycled column. A diagnostic build that logs composer first-responder changes (12 leads, 1 s rotation, 113 recycled switches) showed the sequence. First the recycled column's *previous* composer takes focus from `ColumnVisibilityReaction` (an `onChange` dispatched inside the SwiftUI update). Then, 70–120 ms later, SwiftUI builds the composer for the new thread, and its `makeNSView` task takes focus again. Each focus pays one activation. A fix would defer or re-target the reveal focus so that only the new thread's composer takes it. That changes focus timing in an area `render-path-invariants.md` flags, and on the owner host recycled switches were 9 of 306 in 18 hours (6 of them doubled), so it was left for an owner decision rather than changed overnight.
- **SwiftUI graph update and render on reveal** (`FrameHostingView.layout`, about 16–18% of busy time while switching) is generic. The profile gives no single Tivano frame under it to fix.
- **Field confirmation of the reveal fix** needs the owner's own long timelines. After installing a build with this change, compare `SwitchLatency` lines with `stack rebuilds` against this round's field table.
- Not visually checked in a running app: the Sub-agent Modes routing table (card-level width) and the sidebar head cards (seeded width). Both were reviewed in code only.
