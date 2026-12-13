# Library saves under simultaneous head starts · 2026-12-13

[Owner commission](../architecture/maintenance-triggers.md) · baseline `3ad69add4`

Each first turn needs durable library metadata before provider execution. A burst of
120 heads could queue 120 full saves. The [December startup study](composer-and-library-startup-2026-12-05.md)
also found reports accounted for 61% of the hot JSON and 67% of the archive.
That study did not establish a reliable startup speedup. Measure save cost and
startup separately.

## Write ordering

The main actor submits snapshots in order. Awaited commits and scheduled saves
share a pending action per URL. A later snapshot covers earlier requests, so the
last pending action runs once and resolves all its completions with the same
outcome. A synchronous commit takes pending completions and writes its snapshot
behind any in-flight write before returning. There is no timer. One in-flight
write plus one pending group covers a burst admitted during the first write.
Requests arriving after that group starts can form further groups.
Every waiting continuation receives the original thrown error, including when a
scheduled or synchronous save takes over. Boolean adapters run at the caller boundary.

Structural comparisons include projects, ordered threads, cold partition presence,
migration state and whether reports are inline. Each dirty file is encoded once,
including its generation. Cross-partition moves retain destination-first ordering
and the intermediate cold file for simultaneous moves in both directions.
A partial write retains search invalidations for the retry.

The index receives inserted, changed and removed IDs, including chats affected by
a project rename. It rebuilds metadata on its own queue, unions candidate IDs
across the debounce window and queries existing SQLite rows by batch. Regular
history notifications still force indexing. Startup backfill still reconciles the
full directory. The writer still compares arrays and partitions threads in memory.
Transient index failures retain affected IDs separately until the next library or
history save. A corrupt index is rebuilt with a full backfill, including unchanged chats.

## Forward migration and recovery

Thread metadata stays in partitioned JSON. The edition's `hydra-reports.sqlite`
contains `hydra_report_revisions(hash TEXT PRIMARY KEY, report TEXT NOT NULL, created_at REAL NOT NULL)`.
The lowercase hexadecimal SHA-256 of the exact UTF-8 bytes is the revision key.
The first save of an inline report inserts its revision. Identical texts can share
a row. The writer verifies conflicting rows and never updates them. It uses WAL
and FULL synchronous mode. On success a private copy of each partition stores
`hydra.summaryRef` in place of `hydra.summary`. On failure text stays inline.
An unchanged model can therefore migrate on a later save.

The SQLite transaction commits first. A crash before JSON publication leaves the
old inline copy or the old immutable reference with the matching status, notes
and landing. A failed JSON replacement can leave an unused revision. Recovery
selects winning threads before fetching only their explicit refs in batches of
up to 500. It verifies each digest before exposing text. An absent ref means no
report, including for a reused thread ID. Inline text takes precedence.

A missing database, missing row, invalid digest or read error leaves the ref on
the head and in subsequent saves. `LibraryLoad.unresolvedReportRefs` maps affected
thread IDs to refs and the loader logs their count. Restoring the matching DB
allows resolution on next launch. BUSY and LOCKED get five attempts over about
one second. IO, permissions, memory and lock failures leave files in place. Only
SQLite CORRUPT or NOTADB on read triggers timestamped backup then quarantine,
including WAL, SHM and any rollback journal. Recovery of those bytes is separate.
Back up the whole edition directory with the app closed. A JSON-only copy cannot
restore external reports. Only forward upgrades from inline JSON are supported.

## Revision collection

After the first successful save, then at most once per ten minutes when saving,
a separate serial writer job scans `library.json` and every `library-*.json` in
the edition root. This includes hot and cold previous copies, recovery exports,
before-recovery backups, quarantines and reconcile variants. The scan walks raw
JSON so even a record rejected by a model decoder can protect its report. Any
unreadable or malformed candidate aborts collection. One transaction deletes
only unreferenced revisions older than ten minutes. No live thread ID, cached
text or age alone authorizes deletion. A damaged backup can indefinitely defer
collection.

## App integration for the lead

Insert after the `switch loadResult` in `AppModel.bootstrap`, before
`var didMutateLibraryThreads`. Preserve any existing recovery alert.

```swift
let unavailable = loadResult.unresolvedReportRefs.count
if unavailable > 0 {
    let warning = String(format: Chrome.localized("Tivano couldn't load %lld sub-agent reports. Their references are saved. Restore the report database and restart Tivano to try again."), Int64(unavailable))
    if alert != nil {
        alert?.message += "\\n\\n" + warning
    } else {
        alert = AppAlert(title: "Some sub-agent reports are unavailable", message: warning)
    }
}
```

The corresponding zh-Hans strings are “部分子智能体报告暂时无法读取” and
“Tivano 未能读取 %lld 份子智能体报告。报告引用已保留。恢复报告数据库后，重新启动 Tivano 即可重试。”

## Reproduction on the build host

Run in a quiet interval without parallel compilation. Use separate roots for
each round and alternate baseline and candidate runs at least twice.

- `python3 scripts/library_split_checks.py` exercises hot and archived report
  migration alongside move, downgrade reconciliation and recovery cases.
- `python3 scripts/hydra_report_store_checks.py` compiles instrumented temporary
  copies of the writer and partition store. It counts attempts and encode sites,
  gates the queue until 120 awaited commits are pending, checks synchronous
  takeover and failure fan-out, and exercises rollback boundaries, DB failure,
  corruption, startup, no-op saves, GC, reused IDs, missing refs, retries and
  search recovery. A sentinel error exercises both scheduled and synchronous takeover.
- `python3 scripts/hydra_report_store_checks.py --baseline-root <3ad69add4-source>`
  independently compiles the old production sources with a compatible harness.
  It requires five specific behavioral failures (hot and cold still inline,
  dropped unresolved ref, unbatched commits, transient rebuild and unchanged
  sibling lost after corruption). Compilation failures, timeouts and marker
  mismatches fail the control. The side store did not exist at baseline, so
  revision-specific failure injection runs in the candidate harness.
- `python3 scripts/perf/library_codec_bench.py --synthetic --runs 15` uses
  optimized builds and isolated storage. Each size (2,000 and 5,000 hot threads)
  has 85% heads with unique 6,144-byte reports. The inline comparison measures
  the old pair of encodes and atomic replacement. The candidate measures a
  synchronous title-only save after migration. Both startup samples use actual
  recovery, one warm-up and a report count/length check. Record median and p95,
  file sizes, host load and run order. The inline comparison isolates encoding
  and writing and excludes the old queue and search work.
- `python3 scripts/perf/library_codec_bench.py --library-dir <read-only-copy> --runs 15`
  keeps the historical JSON codec and directory-stat scenarios. Its JSON-only
  startup mirror excludes external report reads. Evaluate the SQLite metadata
  trigger only on real-scale copies with report fill included.
- Run the team scale harness against the baseline and candidate for 12 leads
  with 10 heads each. Record main-thread latency, admission latency, peak and
  settled footprint and any infrastructure failures against the commission.

## Measurements (2026-12-13)

- **`library_split_checks.py` Release-scale partition benchmark**: monolithic `11.18 MB` (`11,179,213 B`) → hot `library.json` **`867 KB` (`867,104 B`, −92.24% vs monolithic, down from `3.1 MB` before moving reports out)**, cold `library-cold.json` `2.35 MB` (`2,345,272 B`).
- **`library_codec_bench.py --synthetic --runs 15` (`-O` isolated storage, 85% sub-agent threads with unique 6 KB reports)**:
  - **2,000 hot threads (1,700 reports)**: `library.json` `12.13 MB` → **`1.80 MB` (−85.2%)**; title-only synchronous save `111.49 ms` median (`122.08 ms` p95) → **`40.85 ms` median (`51.70 ms` p95, `2.73×` faster)**; startup decode + SQLite report fill `64.01 ms` → `90.89 ms` median (`103.28 ms` p95).
  - **5,000 hot threads (4,250 reports)**: `library.json` `30.32 MB` → **`4.50 MB` (−85.2%)**; title-only synchronous save `284.67 ms` median (`306.01 ms` p95) → **`103.25 ms` median (`107.35 ms` p95, `2.76×` faster)**; startup decode + SQLite report fill `231.57 ms` (`290.35 ms` p95) → **`176.01 ms` median (`207.16 ms` p95, −24.0%)**.
  - **SQLite metadata trigger re-evaluation**: even at 5,000 unarchived hot threads, hot `library.json` (`4.50 MB < 10 MB`), startup (`176 ms < 300 ms`), and single save (`103 ms < 250 ms`) all remain comfortably below the per-row SQLite trigger in `docs/architecture/maintenance-triggers.md`.
- **Group-commit burst verification (`hydra_report_store_checks.py`)**: 120 simultaneous awaited `writeOrThrow` commits collapse into `1–2` disk writes with single-encode dirty-partition serialization (all 10 candidate scenarios and all 5 `3ad69add4` negative controls pass).
- **Thor `12 leads × 10 sub-agents` scale runs (`hydra_scale_bench.py`, `-O -wmo`)**:
  - Headless (`--headless`): peak `phys_footprint` `150.2 MiB → 89.0 MiB` (**−40.8%**), `settled − idle` `54.5 MiB → 40.0 MiB` (**−26.6%**), `p99` `1.92 ms → 2.05 ms`, `0` runtime stalls `>= 100 ms` (`max = 85.27 ms`; quit `saveBeforeQuit` unanswered ping `402.9 ms`).
  - Windowed (`--window`, 5 s lead rotation across 12 leads): peak `phys_footprint` `436.4 MiB → 355.0 MiB` (**−18.7%**), `settled − idle` `260.6 MiB → 211.9 MiB` (**−18.7%**), settled open FDs `282 → 104` (**−63.1%**), `p99` `26.74 ms → 23.10 ms` (**−13.6%**), max stall `243.58 ms → 204.90 ms` (**−15.9%**). Remaining `>= 100 ms` windowed stalls (`20` vs `17`) correlate in `SwitchLatency` with `ThreadColumns.keptLimit = 8` eviction/prebuild across 12 rotating leads and `saveBeforeQuit` on app exit.
