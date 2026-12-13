# Queued stream delta coalescing before the main actor (2026-12-13)

Under the sub-agent scale commission (`docs/architecture/maintenance-triggers.md`), a dozen leads run 100–150 concurrent Hydra heads on one Mac. Previously, every decoded stdout frame from every provider process was yielded into an unbounded `AsyncStream` and dispatched one by one on `@MainActor` (`JSONRPCConnection`, `SessionEventQueue`, and `ClaudeSession`). When main-thread load makes consumers lag, thousands of tiny streaming deltas queue up and drive main-actor wakeups, per-frame `SessionEventQueue` closures, and per-frame `queueDelta` calls.

This change replaces `StdioProcess`'s unbounded `AsyncStream` with a lock-protected FIFO that coalesces adjacent queued frames of the same append-only delta while the consumer lags, and lets `JSONRPCConnection` drain queued entries in bounded batches per wake. Frames are never delayed, and nothing merges while the consumer keeps up.

## Design

### 1. Lock-protected FIFO and single-consumer continuation (`StdioProcess.swift`)

- `StdioProcess` replaces `AsyncStream<Entry>` with `MessageQueue`: a `Mutex`-protected head-indexed FIFO (`[QueuedEntry?]`, compacted when `head == count` or `head >= 64 && head * 2 >= count`) plus a single-consumer `Waiter` (`CheckedContinuation` for single-entry `next` or batch `nextBatch`).
- **Zero delay when keeping up**: if a consumer continuation is parked (`waiter != nil`), `enqueue` allocates a `BacklogHold` and resumes the continuation immediately without touching the FIFO or invoking the coalescing rule. Even when no waiter is parked yet, an entry pushed into an empty FIFO caches `.unchecked` and never runs `rule.key` unless a second frame arrives before it is taken.
- **Tail-only coalescing while lagging**: when a new frame arrives while the FIFO is non-empty and `coalescing != nil`, `enqueue` lazily computes and caches the tail entry's key. If both keys are non-nil and equal, it moves the tail entry out of the buffer slot (`buffer[tailIndex] = nil`) so its `JSONValue` tree stays uniquely referenced, and calls `rule.mergeInto(&tail.value, appending: value)` for amortized O(delta) copy-on-write string concatenation. If merging succeeds, the new frame's raw byte count is added to `tail.bytes` and folded into the existing `BacklogHold` via `absorb(_:)`, avoiding both a second queue entry and a second `BacklogHold` allocation.
- **1 MB merged text cap**: each built-in rule enforces `StreamCoalescing.defaultMaxMergedTextBytes` (1,048,576 UTF-8 bytes) before concatenating (`lhsBytes < limit && lhsBytes <= limit - rhsBytes`). Once merged text reaches 1 MB, `mergeInto` returns `false` and the incoming frame starts a fresh FIFO entry.
- **Zero actor hops**: `MessageStream.AsyncIterator.next(isolation:)`, `MessageStream.Frames.AsyncIterator.next(isolation:)`, and `nextBatch(maxCount:isolation:)` forward `isolation: actor` through `MessageQueue.next(isolation:)` / `nextBatch(maxCount:isolation:)`. Both fast-path pops and `withTaskCancellationHandler` + `withCheckedContinuation` inherit the caller's actor isolation directly.
- **Lifecycle and cleanup**:
  - `StdioProcess.deinit` calls `queue.finish()` (matching `AsyncStream.Continuation.deinit`), so a consumer awaiting a deallocated process drains and terminates cleanly.
  - `AsyncIterator` holds a reference-counted `ConsumerLease` whose `deinit` calls `queue.cancel()`. Breaking out of `for await`, dropping the iterator, or cancelling the consumer `Task` immediately cancels the queue, wakes any parked waiter with `nil`, and releases every queued `BacklogHold` outside the lock. Any subsequent `enqueue` returns its reserved bytes to `ingressBytes` immediately.

### 2. Bounded batch delivery (`JSONRPC.swift`)

- `JSONRPCConnection.start()` drains `process.messages.frames` via `iterator.nextBatch(maxCount: 256)` in one lock acquisition per wake and runs today's exact `handle(frame)` code path in arrival order.
- A slice budget caps continuous main-actor work at **256 frames or 4 ms** (`ContinuousClock`), calling `await Task.yield()` before resuming remaining work whenever more entries remain (`batch.hasMore`), the 256-frame cap is reached, or elapsed slice time reaches 4 ms.
- When a single frame arrives after suspension and the queue is now empty (`!batch.hasMore`, `sliceCount < 256`, `< 4 ms`), no extra `Task.yield()` runs before suspending on the next `nextBatch`.
- If `self` deallocates or `process.failureReason != nil` midway through a batch, every remaining unhandled frame in `batch.frames[index...]` has `release()` called explicitly before returning.

### 3. Provider coalescing rules (`StreamCoalescing.swift`, Foundation only)

Wired as one-line `coalescing:` arguments at the three session process construction sites:
- `Tivano/Services/Providers/ACPSession.swift` → `.acpSessionUpdate`
- `Tivano/Services/Providers/CodexSession.swift` → `.codexAppServer`
- `Tivano/Services/Providers/ClaudeSession.swift` → `.claudeStreamJSON`

## Invariants and Equivalence Proofs

### Transport and accounting invariants

1. **Zero delay / no merge while keeping up**: a parked consumer receives the frame directly; coalescing only touches queued, untaken entries.
2. **Never merge across barriers**: only the single tail entry is ever checked against the incoming frame. Non-matching frames (`key == nil` or different key) append after the tail and block earlier entries from merging with later ones.
3. **Never touch a taken entry**: entries are popped under the queue lock before being returned; only in-buffer tail entries are eligible for `mergeInto` and `hold.absorb`.
4. **Raw-byte `outputBacklogLimit` preserved**: every incoming frame reserves its raw wire byte count (`line.count`) against `outputBacklogLimit` (default `256 * 1024 * 1024`) before coalescing. Folding into an existing `BacklogHold` preserves the exact sum of raw bytes and releases it once (`ingress` cleared under `BacklogHold`'s `Mutex`, decrementing `ingressBytes` outside it). Overflowing the cap still fails with `"The agent output backlog exceeded 256 MB."`.
5. **Drain then finish on EOF**: `finish()` sets `finished = true` without dropping queued entries; consumers drain every queued entry in FIFO order and then receive `nil`.
6. **Cancellation and early exit release holds**: `cancel()` (from `onCancel`, pre-cancelled `Task.isCancelled`, or `ConsumerLease.deinit`) drains the FIFO and releases all queued `BacklogHold`s outside the queue lock.

### Per-rule semantic equivalence proofs

#### (a) `.acpSessionUpdate` (`ACPSession.swift:1217-1248`)

- **Matches**: JSON-RPC notifications (`id`, `result`, `error` all absent) with `method == "session/update"`, string `params.sessionId`, `update.sessionUpdate` in `{"agent_message_chunk", "agent_thought_chunk"}`, `update.content.type == "text"`, and string `update.content.text`.
- **Key & guard**: keys on `sessionId` and `sessionUpdate` kind; fast path for canonical 3/2/2/2-key frames, canonical signature on any extra/omitted fields; `merge` also checks `dictionariesEqual` at all four object levels (`top`, `params`, `update`, `content`) ignoring only the nested path down to `content.text`. If **any** other field differs (including `update.messageId`, `jsonrpc`, `annotations`, or `_meta`), the frames do not merge.
- **Consumer proof**:
  - `acceptsSession(params)` checks `params["sessionId"]?.string == expected`: identical for equal `sessionId`.
  - `!isReplaying` does not change between `a` and `b` because the text branches have no `await` (image blocks have `content.type == "image"` and return `key == nil`).
  - `if !text.isEmpty { promptProducedOutput = true }`: `(!a.isEmpty || !b.isEmpty) == !(a + b).isEmpty`.
  - For `agent_message_chunk`: `thoughtID = nil` is idempotent. `id = update["messageId"]?.string.map { "message-\($0)" } ?? messageID ?? nextID("message"); messageID = id`. Because `update["messageId"]` is identical on `a` and `b`, either both use `"message-\(messageId)"`, both reuse existing `messageID`, or `a` calls `nextID("message")` once and sets `messageID` which `b` reuses — identical to calling `nextID("message")` once on `merge(a, b)`.
  - For `agent_thought_chunk`: `id = thoughtID ?? nextID("thought"); thoughtID = id` — same idempotency; because `kind` is in the key, message and thought chunks never merge across each other, preserving `thoughtID = nil` transitions.
  - Kimi synthetic notifications (`ACPSession+Kimi.swift:555-564`) are injected directly from `wire.jsonl` into `handleNotification` without passing through `StdioProcess`, so detached wire ordering is unaffected.

#### (b) `.codexAppServer` (`CodexSession.swift:896-963`)

- **Matches**: JSON-RPC notifications (`id`, `result`, `error` all absent) with string `params.itemId`, string `params.delta`, and `method` in the exact five append-only delta methods handled by `CodexSession.handleNotification`:
  1. `"item/agentMessage/delta"`
  2. `"item/reasoning/summaryTextDelta"`
  3. `"item/reasoning/textDelta"`
  4. `"item/commandExecution/outputDelta"`
  5. `"item/plan/delta"`
- **Excluded**: `"item/reasoning/summaryPartAdded"` (emits `"\n\n"` paragraph separator per occurrence, no `delta` field) and all lifecycle/replace notifications (`item/started`, `item/completed`, `turn/started`, `turn/completed`, `turn/plan/updated`, `turn/diff/updated`, `thread/tokenUsage/updated`, `error`, etc.) return `key == nil` and act as barriers.
- **Key**: `method`, optional `threadId`, optional `turnId`, `itemId`, and every index field in `params` (`index`, `*Index`, `*_index`, such as `summaryIndex` and `contentIndex`).
- **Consumer proof**:
  - Routing `target` (`.lead` vs `.head(eventThread)`) and `sink` depend solely on `params["threadId"]?.string` — identical for equal `threadId`.
  - `"item/agentMessage/delta"`: on `.lead`, `lastAgentMessage` either appends to matching `id` or initializes `(id, delta)`. For `a` then `b`, `(id, prefix + a)` then `(id, prefix + a + b)` (or `(id, a)` then `(id, a + b)`) equals `(id, prefix + (a + b))` (or `(id, a + b)`). Then `sink(.messageDelta(id: id, text: delta))` appends `a + b`.
  - `"item/reasoning/summaryTextDelta"` and `"item/reasoning/textDelta"`: `sink(.reasoningDelta(id: id, text: delta))` appends `a + b` to the same `id` (with `summaryPartAdded` barriers preserved).
  - `"item/commandExecution/outputDelta"`: `sink(.toolOutput(id: id, text: delta))` appends `a + b` to the same `id`.
  - `"item/plan/delta"`: `sink(.planDelta(id: id, text: delta))` appends `a + b` to the same `id`.

#### (c) `.claudeStreamJSON` (`ClaudeSession.swift:456-498`, `604-644`)

- **Matches**: `type == "stream_event"`, `event.type == "content_block_delta"`, integer `event.index`, and `event.delta.type` in:
  1. `"text_delta"` (concatenates `delta.text`)
  2. `"thinking_delta"` (concatenates `delta.thinking`)
  3. `"input_json_delta"` (concatenates `delta.partial_json`)
- **Key**: optional `session_id`, optional `parent_tool_use_id`, `event.index`, and `delta.type`. Deliberately ignores per-event `uuid`, which Claude Code CLI varies on every `stream_event` and `ClaudeSession` never reads for `stream_event`.
- **Consumer proof**:
  - Background-task auto-turn start (`ClaudeSession.swift:460-466`): when `parent == nil`, `isStarted`, `!turnActive`, handling `a` sets `turnActive = true` and emits `.turnStarted` once, so `b` skips the branch — identical to `merge(a, b)`.
  - Stream selection (`mainStream` vs `agentStreams[parent]`) depends solely on `parent_tool_use_id` — identical for equal `parent_tool_use_id`.
  - `handleStreamEvent` looks up `stream.blockIDs[index]` (unchanged by `content_block_delta`):
    - `text_delta`: emits `.messageDelta(id: id, text: a + b)`.
    - `thinking_delta`: emits `.reasoningDelta(id: id, text: a + b)`.
    - `input_json_delta`: currently a no-op in `ClaudeSession` (`blockIDs[index]` is not set for `tool_use` and `switch` falls into `default: break`), so both `a` then `b` and `merge(a, b)` are no-ops today, while coalescing avoids waking `@MainActor` per JSON token during large tool calls and preserves exact concatenated `partial_json` per Anthropic's streaming protocol.
  - `signature_delta`, `content_block_start`, `content_block_stop`, `message_start`, `assistant`, `user`, `system`, `result`, and `control_*` return `key == nil` and stay barriers.

### Chunk-boundary sensitivities

All downstream consumers were audited (`ThreadRuntime.queueDelta`, `TextCleanup.withoutEmDashes`, `ToolCall.appendOutput`, `EphemeralAgentRunner`):

1. **`TextCleanup.withoutEmDashes` (`Tivano/Core/Support/Text.swift:68-101`)**:
   - `mayContainEmDash` scans UTF-8 bytes (`E2 80 94/95`, `E2 B8 BA/BB`) and is invariant across valid JSON string chunks (complete Unicode scalars).
   - `isEmDash(_ character: Character)` matches extended grapheme clusters (`Character`). In the theoretical edge case where chunk `a` ends with an em dash (`U+2014`/`2015`/`2E3A`/`2E3B`) and chunk `b` starts with a combining mark (e.g., `U+0301`), `withoutEmDashes(a) + withoutEmDashes(b)` replaces the em dash with `"-"` before the combining mark, whereas `withoutEmDashes(a + b)` sees a single multi-scalar grapheme cluster and leaves the em dash untouched. Model prose does not attach combining marks to em dashes, so this has no practical impact.
2. **`ToolCall.trimOutput` (`Tivano/Core/Models/Timeline.swift:202-226`) and `EphemeralAgentRunner` `.toolOutput` (`Tivano/App/Control/EphemeralAgentRunner.swift:189-194`)**:
   - `ThreadRuntime.queueDelta` already batches `.toolOutput` in `pendingDeltas` before `ToolCall.appendOutput` calls `trimOutput()` (60 KB limit → 30 KB tail), so trim boundaries already depend on flush batching rather than wire chunking.
   - `EphemeralAgentRunner` guards `if record.output.count < 4_000 { record.output += text }`. Coalescing a large command output burst that crosses 4,000 characters allows the merged chunk (up to the 1 MB cap) into `record.output` in one append instead of stopping at the first chunk crossing 4,000; `record.output` is only ever truncated to `ControlAgentEvent.maxToolSummaryLength` (500 chars) by `sanitize(...)`, so the emitted summary is unchanged.
3. **`ThreadRuntime.queueDelta` first-visible flush (`ThreadRuntime.swift:5148-5158`)**:
   - When multiple deltas are already queued before the first visible flush of a row, coalescing renders all already-arrived text on the immediate first flush instead of rendering only chunk 1 and waiting 33 ms for chunks 2..N. Final text and byte counts are identical.
4. **`EphemeralAgentRunner.emittedTextCount` (`EphemeralAgentRunner.swift:167`)**:
   - Sums `text.count` (Swift `Character` count), which equals `(a + b).count` unless a multi-scalar grapheme cluster is split across two JSON strings.

## How to Measure

1. **Offline correctness and negative control**:
   ```bash
   python3 scripts/stream_coalescing_checks.py
   ```
   Verifies source guards, compiles `StdioProcess.swift`, `StdioFramer.swift`, `JSONValue.swift`, and `StreamCoalescing.swift` with `CoalescingHarness.swift`, and exercises a real child process across all 10 scenarios (including an uncoalesced `coalescing: nil` control run). Fails on baseline `3ad69add4`.

2. **Offline stream micro-benchmark (A/B against `3ad69add4`)**:
   ```bash
   python3 scripts/perf/stdio_stream_bench.py --base 3ad69add4 --rounds 5
   ```
   - Keeps `small` (400k × ~200 B) and `large` (20k × ~4 KB) unchanged to confirm zero fast-path regression when keeping up / uncoalesced.
   - Runs the new `slow` scenario (20,000 original frames = 100 bursts of 199 ACP text deltas + 1 barrier, 50 µs simulated per-frame consumer work) and reports frames delivered, merge ratio, consumer ns per original frame, and wall ns per original frame, verifying exact `text_bytes` and `barriers` on every run.

3. **Full sub-agent scale benchmark on Thor (12 leads × 10 sub-agents)**:
   Run `scripts/perf/hydra_scale_bench.py` against `3ad69add4` per `docs/architecture/maintenance-triggers.md` (`docs/performance/README.md` §8 measurement protocol: `-O -wmo`, quiet host, alternating A/B/A).

## Results (2026-12-13)

### Offline micro-benchmark (`stdio_stream_bench.py --base 3ad69add4 --rounds 5`, 5 rounds of A/B/B/A)

| Scenario | A median (`3ad69add4`) | B median (candidate) | B/A per round: median (range) | Notes |
| --- | --- | --- | --- | --- |
| `small` (ns/frame) | 10,355 | 10,258 | 0.987 (0.901–1.010) | Zero fast-path overhead when keeping up |
| `large` (ns/frame) | 37,661 | 36,889 | 0.984 (0.978–1.032) | Zero fast-path overhead when keeping up |
| `slow` frames delivered (of 20,000) | 20,000 | 4,764 | 0.238 | Merge ratio: A `1.00×` vs B `4.20×` |
| `slow` consumer (ns/orig frame) | 50,032 | 11,923 | 0.249 (0.227–0.252) | `4.02×` less main-actor work under 50 µs/frame lag |
| `slow` wall (ns/orig frame) | 58,321 | 12,826 | 0.231 (0.209–0.232) | `4.33×` faster end-to-end wall time under lag |

### Thor scale benchmark (`hydra_scale_bench.py`, 12 leads × 10 sub-agents vs `3ad69add4`, `-O -wmo`)

| Metric | Baseline (`3ad69add4`) | Candidate | Threshold |
| --- | --- | --- | --- |
| Headless runtime stalls `>= 100 ms` (max) | 0 (48.36 ms) | 0 (85.27 ms; quit-flush ping 402.9 ms) | 0 (`< 100 ms`) |
| Headless main-thread latency `p99` | 1.92 ms | 2.05 ms | `< 33 ms` |
| Headless peak `phys_footprint` (`settled − idle`) | 150.2 MiB (54.5 MiB) | 89.0 MiB (−40.8%) / 40.0 MiB (−26.6%) | `≤ 2 GB` (`≤ 300 MB`) |
| Windowed (5 s lead rotation across 12 leads) `stalls >= 100 ms` (max) | 17 (243.58 ms) | 20 (204.90 ms, −15.9% max) | 0 (remaining stalls traced via `SwitchLatency` to `ThreadColumns.keptLimit = 8` eviction/prebuild across 12 leads + `saveBeforeQuit`) |
| Windowed main-thread latency `p99` | 26.74 ms | 23.10 ms (−13.6%) | `< 33 ms` |
| Windowed peak `phys_footprint` (`settled − idle`) | 436.4 MiB (260.6 MiB) | 355.0 MiB (−18.7%) / 211.9 MiB (−18.7%) | `≤ 2 GB` (`≤ 300 MB`) |
| Settled open FDs (windowed / headless) | 282 / — | 104 (−63.1%) / 74 | `RLIMIT_NOFILE` lifted `256 → 10240` |
| Antigravity ACP 12 × 5 (`admitted_start_p95` / active wall) | `81.10 s` (**FAIL**) / `97.61 s` | **`1.00 s` (−98.8%, `81.1×` faster, PASS)** / **`14.79 s` (−84.9%)** | `≤ 10 s` (`p99 = 0.99 ms`, `max = 5.99 ms`, `0` stalls `>= 33 ms`) |
