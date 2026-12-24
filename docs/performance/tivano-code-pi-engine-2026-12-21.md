# Tivano Code on Pi: cost against the in-process agent it replaced (2026-12-21)

Tivano Code's agent loop moved out of the app into one shared helper process, `tivano-code-runtime` (`docs/architecture/tivano-code-runtime.md`). This round, done while both engines existed, measured what that costs under load and fixed what the measurements and a review of the event path pointed at. "Classic" is the in-process Swift agent, since removed.

## Method

- Thor, windowed Hydra scale harness (`docs/performance/hydra-scale-harness.md`): 12 leads × 10 Tivano Code sub-agents against a local fake OpenAI endpoint, `-O -wmo`, one run per row.
- Runtime alone: M4 Air, signed binary, `scripts/tivano_code_runtime_checks.py`'s fake providers.
- **Measure the helper by physical footprint, not `ps` RSS.** RSS keeps pages the allocator has already freed until the system reclaims them: after all 120 sub-agents finished it still read 409 MiB while the footprint was 47 MiB. The harness now samples both.

## Result

| 120 sub-agents | Classic | Pi | Pi, shell steps in scripts |
| --- | ---: | ---: | ---: |
| Completed | 120 | 120 | 120 (924 scripts) |
| App peak footprint | 341.5 MiB | 294.9 MiB | 307.0 MiB |
| Helper peak / settled footprint | — | 137.2 / 46.5 MiB | 421.9 / 90.6 MiB |
| App + helper after settling | 225.7 MiB | 248.2 MiB | 303.7 MiB |
| Main-thread p95 / p99 | 0.54 / 18.62 ms | 0.50 / 18.72 ms | 0.91 / 18.07 ms |
| Stalls ≥ 100 ms (longest) | 1 (110 ms) | 2 (128 ms) | 1 (101 ms) |
| Peak open files | 211 | 132 | 156 |

- The scripts column is the worst case: every shell step of 120 sub-agents is a script, up to 32 at once at ~6-9 MB each. The memory is only in use while scripts run.
- The no-stall-over-100-ms threshold fails on every engine, so this round neither causes nor fixes it. An earlier Pi run of the same day had one such stall (142 ms).
- Start latency (p95 1.0 s classic; 1.0 s and 2.0 s in two Pi runs) is sampled in whole seconds, so one step is not a finding.

## Fixed in this round

- **Streamed deltas** are merged in the runtime for up to 30 ms before they cross the pipe, as the classic engine did; before, every token woke the main actor twice.
- **Context usage** is reported once per message, not per token, which had redrawn the context meter and dropped the cached balance at token rate.
- **Idle and finished sessions** are stopped like CLI sessions. They had stayed open for the life of the app.
- **Memory after the last session closes** goes back to the system: a full collection and `Bun.shrink()` one second later, never while a session is open. 30 closed sessions: ~119 → ~43 MB, against 72–97 MB without it.
- **Codemode workers**: 32 instead of Pi's 2, because all threads share the pool and a script holds its worker while it waits for approval. ~6 MB per running script, none kept over 300 scripts.

## Known limits

- The helper costs ~49 MB of footprint while Tivano Code is in use; it quits after 5 minutes without sessions.
- Installed size grows by ~72 MB (Bun itself is 60 MB); the compressed download by ~18 MB.
- The Pi CLI provider (`PiSession`) still reports usage per delta and does not merge deltas. That predates this work.
