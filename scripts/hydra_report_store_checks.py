#!/usr/bin/env python3
"""Run the production library writer and recovery paths under isolated capture roots."""
import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
from library_split_checks import ROOT, collect_sources, resolve_toolchain


def instrument(path: Path, tmp: Path, edits: list[tuple[str, str, int]]) -> str:
    source = path.read_text()
    for marker, replacement, count in edits:
        if source.count(marker) != count:
            raise RuntimeError(f"{path.name}: expected {count} occurrences of {marker!r}")
        source = source.replace(marker, replacement)
    copy = tmp / path.name
    copy.write_text(source)
    return str(copy)


def negative_control(root: Path, tmp: Path, fixture: Path, compiler: list[str]) -> None:
    """Compile the pre-migration implementation without the candidate's new source or API."""
    base = root.resolve(strict=True)
    store = base / "Tivano/Services/Store"
    files = sorted((base / "Tivano/Core").rglob("*.swift"))
    if not files or base == ROOT:
        raise RuntimeError("expected a separate 3ad69add4 source tree")
    sources = [str(p) for p in files]
    sources.extend(str(store / name) for name in ("ControlHistoryReader.swift", "DocumentPrefetch.swift"))
    start = "private func writePartitioned(_ library: Library, root: URL) throws -> Int {"
    sources.append(instrument(store / "LibraryPartitionStore.swift", tmp, [
        (start, start + "\n        Probe.attempts.withLock { $0 += 1 }", 1),
    ]))
    action = "let size = try writeAction()"
    admission = "queue.async { [self] in\n                do {\n                    " + action
    sources.append(instrument(store / "Storage.swift", tmp, [
        (admission, "Probe.admitted.withLock { $0 += 1 }\n            " + admission, 1),
    ]))
    query = "existing = try loadExistingRowsOnWriteQueue(db: db)\n        } catch {\n            if retryOnCorrupt {"
    rebuild = "private nonisolated func rebuildDatabaseFilesOnWriteQueue() {"
    sources.append(instrument(store / "ThreadSearchIndex.swift", tmp, [
        (query, """let fault = Probe.searchError.withLock { code in
                defer { code = SQLITE_OK }
                return code
            }
            if fault != SQLITE_OK { throw classifyError(fault) }
            """ + query, 1),
        (rebuild, rebuild + "\n        Probe.rebuilds.withLock { $0 += 1 }", 1),
    ]))
    binary = tmp / "baseline-harness"
    subprocess.run([*compiler, "-D", "INLINE_BASELINE", *sources, str(fixture), "-o", str(binary)],
                   cwd=tmp, check=True, timeout=150)
    for scenario, reason in (("migration", "still-inline"), ("unavailable", "reference-dropped"),
                             ("group", "unbatched"), ("search-busy", "transient-rebuilt"),
                             ("search-corrupt", "sibling-lost")):
        result = subprocess.run([str(binary), scenario, "--website-captures", str(tmp / scenario)],
                                cwd=tmp, timeout=15, text=True, stdout=subprocess.PIPE)
        if result.returncode != 42 or result.stdout.strip() != f"REJECT {scenario} {reason}":
            raise RuntimeError(f"unexpected negative control {scenario}: {result.returncode} {result.stdout!r}")
        print(result.stdout.strip())


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline-root", type=Path, help="run behavioral negative controls against 3ad69add4")
    args = parser.parse_args()
    swiftc, sdk, arch = resolve_toolchain()
    fixture = ROOT / "scripts/fixtures/hydra_reports/ReportStoreHarness.swift"
    store = ROOT / "Tivano/Services/Store"
    with tempfile.TemporaryDirectory(prefix="tivano-hydra-reports-") as directory:
        tmp = Path(directory).resolve()
        compiler = [swiftc, "-swift-version", "6", "-parse-as-library", "-D", "DEBUG",
                    "-enable-upcoming-feature", "InferIsolatedConformances",
                    "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                    "-sdk", sdk, "-target", f"{arch}-apple-macosx15.0",
                    "-module-cache-path", str(tmp / "cache"), "-j", "4", "-lsqlite3"]
        if args.baseline_root:
            negative_control(args.baseline_root, tmp, fixture, compiler)
            return
        sources = collect_sources()
        partition = store / "LibraryPartitionStore.swift"
        writer = store / "Storage.swift"
        for target in (partition, writer, store / "HydraReportStore.swift"):
            if sources.count(str(target)) != 1:
                raise RuntimeError(f"missing or duplicate target {target}")
        body = partition.read_text()
        if body.count(".encode(") != 2:
            raise RuntimeError("expected exactly two partition encode sites (hot and cold)")
        start = "private func writePartitioned(_ library: Library, root: URL) throws -> Int {"
        encode = "let data = try encoder.encode(payload)"
        sources[sources.index(str(partition))] = instrument(partition, tmp, [
            (start, start + "\n        Probe.attempts.withLock { $0 += 1 }", 1),
            (encode, "Probe.encodes.withLock { $0 += 1 }\n            " + encode, 2),
            ("try data.write(to: hotURL, options: .atomic)",
             "if Probe.reject.withLock({ $0 }) { throw Probe.Sentinel.replacement }\n"
             "            try data.write(to: hotURL, options: .atomic)", 1),
        ])
        admission = "enqueue(for: url, action: { try writeAction() }) { continuation.resume(with: $0) }"
        sync = "let completions = pending.withLock { $0.removeValue(forKey: url)?.completions ?? [] }"
        sources[sources.index(str(writer))] = instrument(writer, tmp, [
            (admission, admission + "\n            Probe.admitted.withLock { $0 += 1 }", 1),
            (sync, sync + "\n        if !completions.isEmpty { Probe.release.signal() }", 1),
        ])
        reports = store / "HydraReportStore.swift"
        opening = "let rc = sqlite3_open_v2(url.path, &connection, flags, nil)"
        sources[sources.index(str(reports))] = instrument(reports, tmp, [
            (opening, """if !create && !writable {
                Probe.openCount.withLock { $0 += 1 }
                try check(Probe.openError.withLock { $0 })
            }
            """ + opening, 1),
        ])
        search = store / "ThreadSearchIndex.swift"
        candidate = "existing = try loadExistingRowsOnWriteQueue(db: db, matching: threadIDs)"
        rebuild = "private nonisolated func rebuildDatabaseFilesOnWriteQueue() {"
        sources[sources.index(str(search))] = instrument(search, tmp, [
            (candidate, """let fault = Probe.searchError.withLock { code in
                defer { code = SQLITE_OK }
                return code
            }
            if fault != SQLITE_OK { throw classifyError(fault) }
            """ + candidate, 1),
            (rebuild, rebuild + "\n        Probe.rebuilds.withLock { $0 += 1 }", 1),
        ])
        binary = tmp / "report-store-harness"
        subprocess.run([*compiler, *sources, str(fixture), "-o", str(binary)], cwd=tmp, check=True, timeout=150)
        for scenario in ("reports", "fallback", "burst", "sync", "failure", "sync-failure",
                         "scheduled-failure", "search", "unavailable", "collection"):
            isolation = "--control-replay" if scenario == "search" else "--website-captures"
            run = subprocess.run([str(binary), scenario, isolation, str(tmp / scenario)],
                                 cwd=tmp, check=True, timeout=15, text=True, stdout=subprocess.PIPE)
            if run.stdout.strip() != f"PASS {scenario}":
                raise RuntimeError(f"unexpected {scenario} result {run.stdout!r}")
            print(run.stdout.strip())


if __name__ == "__main__":
    main()
