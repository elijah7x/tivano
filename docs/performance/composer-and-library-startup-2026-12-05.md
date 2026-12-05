# Composer keystrokes and library startup decode (2026-12-05)

Two rounds on the owner host: one kept (composer), one measured and withdrawn (library startup).

## Composer: one serialization per keystroke

### Product change

`ComposerNSTextView` serialized the whole draft twice for every keystroke (once to compare it with the bound text, once to publish it), and counted attachments by scanning every UTF-16 unit for `0xFFFC`. It now keeps the serialized text in a cache. The cache is tied to the current text storage object and cleared synchronously by that storage's `didProcessEditingNotification`. The observer is re-registered when the storage changes and removed in `deinit`. Attachments are counted from the `.attachment` attribute runs.

What gets sent, what the binding sees and when it updates are unchanged. Nothing visual changed.

### Measurement

`python3 scripts/perf/composer_serialize_bench.py --rounds 4` compiles the real `FileMentions.swift` and `FileMentionText.swift` with the old and new keystroke paths into one `-O -wmo` binary, and runs them in alternating old, new, old, new rounds. Load average was about 3.2, and all rounds agreed. Results are per keystroke:

| Draft | Old (µs) | New (µs) | Speedup |
| --- | --- | --- | --- |
| 10k characters, 10 mentions | 399.5 | 159.7 | 2.5× |
| 50k characters, 10 mentions | 1982.6 | 781.5 | 2.5× |
| 10k characters, no mentions | 526.1 | 26.8 | 19.6× |
| 1k characters, 50 mentions | 54.6 | 31.9 | 1.7× |

`composer_typing_checks` (fast, read-only) guards the four structural invariants: attribute-run counting, the storage-identity-checked cache, a synchronous observer bound to the exact storage, and observer removal in `deinit`.

## Library startup: archive decoded alongside the hot index (withdrawn)

### Hypothesis

`Storage.loadLibraryRecovering()` reads and decodes `library.json`, then `library-cold.json` (12.7 MB on the owner's library, 1,760 threads). An earlier measurement this session put the startup sequence at 307 ms median, over the 300 ms trigger in `docs/architecture/maintenance-triggers.md`. If the archive were read and decoded on a second thread while the hot index decodes, startup should drop to roughly the archive's own cost.

### Variant tried

A Foundation-only helper started the archive read and decode on a `userInitiated` queue at the top of `loadLibraryRecovering()`, using a decoder of its own. At the existing read point, its bytes and decode result were taken only if the file was still the same one. "Same" meant `stat` device, inode, size, mtime and ctime, checked after the read and again at the read point. Otherwise the file was read as before. A decode error went through the same recovery path with the same bytes. `library_split_checks` passed with a new staleness case and a source guard, and every mutation of the guard failed as intended.

### Measurement

`python3 scripts/perf/library_codec_bench.py --library-dir <read-only copy> --runs 15` was run with a temporary prefetched variant of the bench's startup mirror. The steps ran as sequential (A), prefetched (B), then sequential again (A′) on the same binary, and before measuring, the bench checked that both variants loaded identical libraries. Six rounds ran with load average 4.5–5.5; a background memory server held one core throughout. Medians in ms:

| Round | A | B | A′ | B ÷ mean(A, A′) |
| --- | --- | --- | --- | --- |
| 1 | 173.5 | 111.5 | 137.9 | 0.72 |
| 2 | 149.9 | 168.6 | 150.7 | 1.12 |
| 3 | 134.2 | 117.7 | 127.7 | 0.90 |
| 4 | 134.8 | 192.9 | 153.4 | 1.34 |
| 5 | 159.4 | 129.5 | 159.9 | 0.81 |
| 6 | 177.5 | 184.3 | 159.7 | 1.09 |

The mean ratio is about 1.0, with a worst round 34% slower. Under this host's normal background load, the second thread does not reliably overlap: it may run on an efficiency core while the main thread waits, and two large decodes compete for the allocator.

### Decision

The variant was withdrawn: no product, check or bench change remains. The sequential startup sequence measures 134–177 ms median when no compiler runs, below the 300 ms trigger. The earlier 307 ms figure was taken while builds and checks were running and should not be cited.

If startup decode approaches the trigger again, the larger lever is the archive's size, not concurrency. The Hydra job summaries are 67% of `library-cold.json` and 61% of `library.json`. Moving them out of the library files is a format change and needs an owner decision.

### Follow-up: library files without the sub-agent reports

To size that lever, both files of the read-only copy were re-serialized by one Python serializer. Variant A kept their content; variant B dropped `threads[].hydra.summary`, the optional full report of each sub-agent (1,568 threads have one). Sizes:

| File | A (bytes) | B (bytes) | Change |
| --- | --- | --- | --- |
| `library.json` | 3,320,877 | 1,634,917 | −51% |
| `library-cold.json` | 14,036,497 | 6,034,376 | −57% |

Timing ran A, B, A, B, A on one binary with load average 4.5–6 from other apps. It was too noisy to rank: A's startup median ranged 100.7–199.1 ms. The first, quietest pair gave 100.7 → 80.0 ms startup and 72.3 → 57.8 ms archive decode (about −20%). A sixth run did not compile because a source file changed during the build.

Reading: the reports halve the bytes on disk and in every save, but decode time falls much less than size. A long string costs little to decode next to the many small objects around it. With startup at roughly 100–180 ms, well under the 300 ms trigger, a format migration is not justified on startup time alone. Its case would rest on save size and memory, and that needs a measurement on a quiet machine first.
