# Agent output stream: per-frame backlog accounting (2026-12-05)

Three runs on the owner host after the output backlog bound landed. Result: a small, consistent per-frame cost of 0.2–0.3 µs; kept.

## Change measured

`StdioProcess` now counts each decoded frame's bytes until the session has handled it, and stops a session once 256 MB is waiting (`BacklogHold`, released exactly once). Every frame now allocates a hold object and takes a lock to reserve and to release; before, the stream carried a plain value and a byte-count callback. A review flagged this as added cost on the streaming hot path.

## Measurement

`python3 scripts/perf/stdio_stream_bench.py --rounds 5` builds one harness twice with `-O -wmo`: against `StdioProcess.swift`, `StdioFramer.swift` and `JSONValue.swift` at a Git ref (A, `ec219278b` here) and in the working tree (B). `/bin/cat` replays the fixtures through `StdioProcess.messages`, and every frame is read and its decoded value touched. Fixtures, generated deterministically in a temporary folder:

- `small`: 400,000 streaming-text notifications of about 200 bytes (84 MB).
- `large`: 20,000 tool-output notifications of about 4 KB (87 MB).

Run 1 used an ad hoc copy of the same harness: 7 rounds of A, B then B, A. Load average was 3–10 throughout, from a full `verify.py` run in another checkout. Values are in ns per frame.

| Fixture | A median | B median | A fastest | B fastest | B/A per round: median (range) |
| --- | --- | --- | --- | --- | --- |
| small | 17,868 | 20,532 | 10,228 | 10,060 | 0.995 (0.951–1.762) |
| large | 56,634 | 67,732 | 37,649 | 37,521 | 0.999 (0.898–1.635) |

The paired per-round ratio centers on 1.0, and the fastest runs of A and B agree within 2%. The gap between the medians comes from two rounds (4 and 7) with load spikes, which hit whichever binary was running at that moment.

Run 2 used the script as checked in, 5 rounds, with load average 4.8–7.8 from other work on the machine:

| Fixture | A median | B median | A fastest | B fastest | B/A per round: median (range) |
| --- | --- | --- | --- | --- | --- |
| small | 16,313 | 16,945 | 13,186 | 13,302 | 1.097 (1.042–1.120) |
| large | 47,123 | 47,022 | 39,595 | 39,520 | 0.933 (0.905–1.010) |

The two fixtures moved in opposite directions, by more than the accounting could cost, so this run says more about the load than about the change.

Run 3 used 7 rounds in a quiet window, with load average 2.5–3.7:

| Fixture | A median | B median | A fastest | B fastest | B/A per round: median (range) |
| --- | --- | --- | --- | --- | --- |
| small | 10,200 | 10,494 | 10,072 | 10,108 | 1.023 (1.000–1.043) |
| large | 37,777 | 37,929 | 36,839 | 37,565 | 1.005 (1.002–1.010) |

B was slower in all 14 paired rounds of run 3, so the cost is real: about 0.2–0.3 µs per frame, which is 2.3% of a small frame and 0.5% of a large one. That matches what B adds per frame: one hold allocation, and the hold's own lock, taken when the frame is released and again in `deinit`. At best a frame costs about 10 µs (small) or 38 µs (large) end to end, mostly reading and parsing. Agents stream at most a few thousand frames a second, so the accounting stays well under 0.1% of one core.

## Decision

Kept as is. The hold object is what releases each frame's bytes exactly once, which keeps the bound correct on every path. If a profile ever shows this path, the cheapest step is an atomic released flag in place of the hold's lock, which takes the second release in `deinit` off the lock. Not done now: it changes the exactly-once release for about 0.1 µs a frame.

Not covered: the session side, meaning JSON-RPC dispatch and the per-session event queue. A code review found it adds no actor hops.
