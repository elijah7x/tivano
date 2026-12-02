#!/usr/bin/env python3
"""Monthly bug-fix ledger and Fix-Class trailer validator.

Bug-fix commits on main carry a blank line after the subject followed by a
`Fix-Class: <bucket>` trailer, where `<bucket>` is one of:
    render, lifecycle, vendor, storage, checks, other

By default this script prints a monthly bucket table (plus hotspot attribution
for ThreadRuntime.swift, ThreadTimeline.swift, ACPSession.swift, Storage.swift,
and Hydra). Pass `--json` for structured output, `--check` to fail on any
invalid `Fix-Class:` trailer, or `--include-historical` to classify untagged
pre-ledger fix commits into a separate non-authoritative heuristic section.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Sequence

ROOT = Path(__file__).resolve().parents[1]

VALID_BUCKETS: tuple[str, ...] = (
    "render",
    "lifecycle",
    "vendor",
    "storage",
    "checks",
    "other",
)
VALID_BUCKET_SET: frozenset[str] = frozenset(VALID_BUCKETS)

HOTSPOT_ORDER: tuple[str, ...] = (
    "ThreadRuntime.swift",
    "ThreadTimeline.swift",
    "ACPSession.swift",
    "Storage.swift",
    "Hydra",
)

FIX_CLASS_LINE_RE = re.compile(r"^fix-class\s*:\s*(.*)$", re.IGNORECASE)
MONTH_RE = re.compile(r"^(\d{4})-(\d{2})$")
DATE_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})$")
FIX_SUBJECT_RE = re.compile(
    r"^(?:fix(?:es|ed|ing)?|bugfix|hotfix|repair|resolve|prevent|guard|heal|restore|avoid|harden|stop)\b"
    r"|\b(?:fix(?:es|ed|ing)?|bug|crash(?:es|ed|ing)?|regression|blank|stall(?:s|ed|ing)?"
    r"|hang(?:s|ing)?|leak(?:s|ed|ing)?|race|deadlock|freeze|corrupt(?:ion|ed)?)\b",
    re.IGNORECASE,
)

STORAGE_FILENAMES = frozenset({
    "Storage.swift",
    "StoragePaths.swift",
    "SharedLibraryLease.swift",
    "AppModel+Storage.swift",
    "LegacyMigration.swift",
})


@dataclass(frozen=True)
class CommitRecord:
    sha: str
    date: str
    month: str
    subject: str
    body: str
    files: tuple[str, ...]


def clean_git_env() -> dict[str, str]:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"):
        env.pop(name, None)
    return env


def parse_since(value: str) -> str:
    month_match = MONTH_RE.fullmatch(value.strip())
    if month_match:
        month_num = int(month_match.group(2))
        if not 1 <= month_num <= 12:
            raise ValueError(f"invalid --since month: {value!r}")
        return f"{value.strip()}-01"
    date_match = DATE_RE.fullmatch(value.strip())
    if date_match:
        try:
            datetime.strptime(value.strip(), "%Y-%m-%d")
        except ValueError as error:
            raise ValueError(f"invalid --since date: {value!r}") from error
        return value.strip()
    raise ValueError(f"--since must be YYYY-MM or YYYY-MM-DD, got: {value!r}")


def parse_month(value: str) -> str:
    stripped = value.strip()
    match = MONTH_RE.fullmatch(stripped)
    if not match or not 1 <= int(match.group(2)) <= 12:
        raise ValueError(f"--month must be YYYY-MM, got: {value!r}")
    return stripped


def is_release_commit(subject: str) -> bool:
    return subject.startswith("Prepare Tivano ") or subject == "Prepare Tivano"


def extract_fix_classes(body: str) -> tuple[list[str], list[tuple[str, str]]]:
    valid: list[str] = []
    invalid: list[tuple[str, str]] = []
    for line in body.splitlines():
        match = FIX_CLASS_LINE_RE.match(line)
        if not match:
            continue
        raw_value = match.group(1).strip()
        normalized = raw_value.lower()
        if normalized in VALID_BUCKET_SET:
            if normalized not in valid:
                valid.append(normalized)
        else:
            invalid.append((line.strip(), raw_value))
    return valid, invalid


def matched_hotspots(files: Sequence[str]) -> list[str]:
    hits: set[str] = set()
    for raw_path in files:
        path = raw_path.replace("\\", "/")
        name = Path(path).name
        if path == "Tivano/App/Runtime/ThreadRuntime.swift" or name == "ThreadRuntime.swift":
            hits.add("ThreadRuntime.swift")
        if path == "Tivano/App/Views/Chat/ThreadTimeline.swift" or name == "ThreadTimeline.swift":
            hits.add("ThreadTimeline.swift")
        if path == "Tivano/Services/Providers/ACPSession.swift" or name == "ACPSession.swift":
            hits.add("ACPSession.swift")
        if path == "Tivano/Services/Store/Storage.swift" or name == "Storage.swift":
            hits.add("Storage.swift")
        if path.endswith(".swift") and (
            path.startswith((
                "Tivano/App/AppModel+Hydra",
                "Tivano/App/Hydra",
                "Tivano/Core/Models/Hydra",
                "Tivano/App/Views/Chat/Hydra",
            ))
            or name.startswith("Hydra")
            or "+Hydra" in name
        ):
            hits.add("Hydra")
    return [name for name in HOTSPOT_ORDER if name in hits]


def looks_like_fix_commit(subject: str) -> bool:
    return bool(FIX_SUBJECT_RE.search(subject))


def classify_historical_bucket(subject: str, files: Sequence[str]) -> str:
    normalized_files = [f.replace("\\", "/") for f in files]
    if normalized_files and all(f.startswith("scripts/") for f in normalized_files):
        return "checks"
    if any(
        f.startswith("Tivano/Services/Store/") or Path(f).name in STORAGE_FILENAMES
        for f in normalized_files
    ):
        return "storage"
    if any(f.startswith("Tivano/Services/Providers/") for f in normalized_files):
        return "vendor"
    if any(
        f.startswith(("Tivano/UI/", "Tivano/App/Views/", "Tivano/App/Window/"))
        for f in normalized_files
    ):
        return "render"
    if any(
        f.startswith(("Tivano/App/Runtime/", "Tivano/App/Control/"))
        or Path(f).name.startswith("AppModel")
        or "+Hydra" in f
        or "/Hydra" in f
        for f in normalized_files
    ):
        return "lifecycle"

    lowered = subject.lower()
    if any(k in lowered for k in ("library.json", "storage", "keychain", "backup", "migration", "persist")):
        return "storage"
    if any(k in lowered for k in ("acp", "kimi", "codex", "claude", "antigravity", "minimax", "dsh", "omp", "provider", "vendor")):
        return "vendor"
    if any(k in lowered for k in ("render", "timeline", "markdown", "layout", "scroll", "blank", "textview", "cursor", "selection", "popover", "window")):
        return "render"
    if any(k in lowered for k in ("lifecycle", "runtime", "hydra", "subagent", "session", "turn", "idle", "reap", "background", "retry", "recover")):
        return "lifecycle"
    if any(k in lowered for k in ("verify", "check", "ci ", "blackbox", "harness", "fixture")):
        return "checks"
    return "other"


def empty_bucket_counts() -> dict[str, int]:
    counts = {bucket: 0 for bucket in VALID_BUCKETS}
    counts["total"] = 0
    return counts


def record_counts(
    months_map: dict[str, dict[str, int]],
    totals: dict[str, int],
    hotspots_by_month: dict[str, dict[str, dict[str, int]]],
    hotspots_totals: dict[str, dict[str, int]],
    month: str,
    buckets: Sequence[str],
    hotspots: Sequence[str],
) -> None:
    month_row = months_map.setdefault(month, empty_bucket_counts())
    for bucket in buckets:
        month_row[bucket] += 1
        month_row["total"] += 1
        totals[bucket] += 1
        totals["total"] += 1
        for hotspot in hotspots:
            month_hotspots = hotspots_by_month.setdefault(month, {})
            h_row = month_hotspots.setdefault(hotspot, empty_bucket_counts())
            h_row[bucket] += 1
            h_row["total"] += 1
            h_tot = hotspots_totals.setdefault(hotspot, empty_bucket_counts())
            h_tot[bucket] += 1
            h_tot["total"] += 1


def load_commits(repo: Path, rev: str) -> list[CommitRecord]:
    cmd = [
        "git",
        "-C",
        str(repo),
        "-c",
        "core.quotePath=false",
        "log",
        "--no-merges",
        "--no-renames",
        "--root",
        "--name-only",
        "--format=%x1e%H%x1f%ci%x1f%s%x1f%b%x1f",
        rev,
        "--",
    ]
    result = subprocess.run(
        cmd,
        env=clean_git_env(),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=60,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
        raise RuntimeError(f"git log failed for {rev!r} in {repo}: {detail}")

    commits: list[CommitRecord] = []
    chunks = result.stdout.split("\x1e")
    for raw_record in chunks[1:]:
        head_parts = raw_record.split("\x1f", 3)
        if len(head_parts) != 4 or "\x1f" not in head_parts[3]:
            raise RuntimeError(f"Malformed git log record: {raw_record[:80]!r}")
        sha, date_iso, subject, rest = head_parts
        body, files_raw = rest.rsplit("\x1f", 1)
        sha = sha.strip()
        date_iso = date_iso.strip()
        if len(date_iso) < 10:
            raise RuntimeError(f"Unexpected commit date {date_iso!r} for {sha}")
        files = tuple(line.strip() for line in files_raw.splitlines() if line.strip())
        commits.append(
            CommitRecord(
                sha=sha,
                date=date_iso[:10],
                month=date_iso[:7],
                subject=subject.strip(),
                body=body,
                files=files,
            )
        )
    return commits


def sort_nested_hotspots(
    hotspots_by_month: dict[str, dict[str, dict[str, int]]],
) -> dict[str, dict[str, dict[str, int]]]:
    ordered: dict[str, dict[str, dict[str, int]]] = {}
    for month in sorted(hotspots_by_month):
        month_map = hotspots_by_month[month]
        ordered[month] = {
            name: month_map[name]
            for name in HOTSPOT_ORDER
            if name in month_map
        }
        for name in sorted(month_map):
            if name not in ordered[month]:
                ordered[month][name] = month_map[name]
    return ordered


def sort_hotspot_totals(
    hotspots_totals: dict[str, dict[str, int]],
) -> dict[str, dict[str, int]]:
    ordered: dict[str, dict[str, int]] = {
        name: hotspots_totals[name]
        for name in HOTSPOT_ORDER
        if name in hotspots_totals
    }
    for name in sorted(hotspots_totals):
        if name not in ordered:
            ordered[name] = hotspots_totals[name]
    return ordered


def build_report(
    repo: Path,
    rev: str,
    since: str | None = None,
    month: str | None = None,
    include_historical: bool = False,
) -> dict[str, object]:
    since_date = parse_since(since) if since is not None else None
    target_month = parse_month(month) if month is not None else None

    commits = load_commits(repo, rev)

    scanned_commits = 0
    skipped_release_commits = 0
    tagged_commits = 0
    invalid_trailers: list[dict[str, str]] = []

    months_map: dict[str, dict[str, int]] = {}
    totals = empty_bucket_counts()
    hotspots_by_month: dict[str, dict[str, dict[str, int]]] = {}
    hotspots_totals: dict[str, dict[str, int]] = {}

    hist_commit_count = 0
    hist_months: dict[str, dict[str, int]] = {}
    hist_totals = empty_bucket_counts()
    hist_hotspots_by_month: dict[str, dict[str, dict[str, int]]] = {}
    hist_hotspots_totals: dict[str, dict[str, int]] = {}

    for commit in commits:
        if since_date is not None and commit.date < since_date:
            continue
        if target_month is not None and commit.month != target_month:
            continue
        if is_release_commit(commit.subject):
            skipped_release_commits += 1
            continue

        scanned_commits += 1
        valid_buckets, invalid_entries = extract_fix_classes(commit.body)
        hotspots = matched_hotspots(commit.files)

        for raw_line, raw_value in invalid_entries:
            invalid_trailers.append(
                {
                    "sha": commit.sha,
                    "month": commit.month,
                    "subject": commit.subject,
                    "line": raw_line,
                    "value": raw_value,
                }
            )

        if valid_buckets:
            tagged_commits += 1
            record_counts(
                months_map,
                totals,
                hotspots_by_month,
                hotspots_totals,
                commit.month,
                valid_buckets,
                hotspots,
            )
        elif not invalid_entries and include_historical and looks_like_fix_commit(commit.subject):
            hist_commit_count += 1
            bucket = classify_historical_bucket(commit.subject, commit.files)
            record_counts(
                hist_months,
                hist_totals,
                hist_hotspots_by_month,
                hist_hotspots_totals,
                commit.month,
                (bucket,),
                hotspots,
            )

    sorted_months = {m: months_map[m] for m in sorted(months_map)}
    report: dict[str, object] = {
        "repo": str(repo.resolve()),
        "rev": rev,
        "since": since,
        "month": target_month,
        "valid_buckets": list(VALID_BUCKETS),
        "scanned_commits": scanned_commits,
        "skipped_release_commits": skipped_release_commits,
        "tagged_commits": tagged_commits,
        "valid": len(invalid_trailers) == 0,
        "invalid_trailers": invalid_trailers,
        "months": sorted_months,
        "totals": totals,
        "hotspots_by_month": sort_nested_hotspots(hotspots_by_month),
        "hotspots_totals": sort_hotspot_totals(hotspots_totals),
    }

    if include_historical:
        report["historical_heuristic"] = {
            "note": "Heuristic classification of untagged commits; separate from authoritative Fix-Class trailers.",
            "commit_count": hist_commit_count,
            "months": {m: hist_months[m] for m in sorted(hist_months)},
            "totals": hist_totals,
            "hotspots_by_month": sort_nested_hotspots(hist_hotspots_by_month),
            "hotspots_totals": sort_hotspot_totals(hist_hotspots_totals),
        }

    return report


def format_bucket_table(
    months: dict[str, dict[str, int]],
    totals: dict[str, int],
    empty_message: str,
) -> list[str]:
    if not months:
        return [empty_message]
    columns = (*VALID_BUCKETS, "total")
    widths = {col: max(len(col), 5) for col in columns}
    for row in [*months.values(), totals]:
        for col in columns:
            widths[col] = max(widths[col], len(str(row[col])))
    month_w = max(8, *(len(m) for m in months))

    header = f"{'Month':<{month_w}}  " + "  ".join(f"{col:>{widths[col]}}" for col in columns)
    divider = f"{'-' * month_w}  " + "  ".join("-" * widths[col] for col in columns)
    lines = [header, divider]
    for m, row in months.items():
        lines.append(
            f"{m:<{month_w}}  " + "  ".join(f"{row[col]:>{widths[col]}}" for col in columns)
        )
    lines.append(divider)
    lines.append(
        f"{'TOTAL':<{month_w}}  " + "  ".join(f"{totals[col]:>{widths[col]}}" for col in columns)
    )
    return lines


def format_hotspot_table(
    hotspots_by_month: dict[str, dict[str, dict[str, int]]],
) -> list[str]:
    rows: list[tuple[str, str, dict[str, int]]] = []
    for month, hotspots in hotspots_by_month.items():
        for name, counts in hotspots.items():
            rows.append((month, name, counts))
    if not rows:
        return []

    columns = (*VALID_BUCKETS, "total")
    widths = {col: max(len(col), 5) for col in columns}
    for _, _, counts in rows:
        for col in columns:
            widths[col] = max(widths[col], len(str(counts[col])))
    month_w = max(8, *(len(m) for m, _, _ in rows))
    hotspot_w = max(len("Hotspot"), *(len(h) for _, h, _ in rows))

    header = (
        f"{'Month':<{month_w}}  {'Hotspot':<{hotspot_w}}  "
        + "  ".join(f"{col:>{widths[col]}}" for col in columns)
    )
    divider = (
        f"{'-' * month_w}  {'-' * hotspot_w}  "
        + "  ".join("-" * widths[col] for col in columns)
    )
    lines = [header, divider]
    for month, name, counts in rows:
        lines.append(
            f"{month:<{month_w}}  {name:<{hotspot_w}}  "
            + "  ".join(f"{counts[col]:>{widths[col]}}" for col in columns)
        )
    return lines


def format_human_report(report: dict[str, object]) -> str:
    lines: list[str] = [
        "Fix-Class Ledger (authoritative trailers)",
        (
            f"Repo: {report['repo']}  Rev: {report['rev']}  "
            f"Scanned: {report['scanned_commits']}  "
            f"Skipped release: {report['skipped_release_commits']}  "
            f"Tagged: {report['tagged_commits']}"
        ),
    ]
    filters: list[str] = []
    if report["since"] is not None:
        filters.append(f"since={report['since']}")
    if report["month"] is not None:
        filters.append(f"month={report['month']}")
    if filters:
        lines.append("Filters: " + ", ".join(filters))

    lines.append("")
    lines.extend(
        format_bucket_table(
            report["months"],  # type: ignore[arg-type]
            report["totals"],  # type: ignore[arg-type]
            "(no tagged Fix-Class commits in range)",
        )
    )

    hotspot_lines = format_hotspot_table(report["hotspots_by_month"])  # type: ignore[arg-type]
    if hotspot_lines:
        lines.append("")
        lines.append("Hotspots by month (authoritative):")
        lines.extend(hotspot_lines)

    invalid_trailers: list[dict[str, str]] = report["invalid_trailers"]  # type: ignore[assignment]
    if invalid_trailers:
        lines.append("")
        lines.append(f"Invalid Fix-Class trailers ({len(invalid_trailers)}):")
        for item in invalid_trailers:
            lines.append(
                f"  - {item['sha'][:12]} ({item['month']}): {item['value']!r} "
                f"in {item['subject']!r} (valid: {', '.join(VALID_BUCKETS)})"
            )

    if "historical_heuristic" in report:
        hist = report["historical_heuristic"]
        lines.append("")
        lines.append(
            f"Historical heuristic (untagged commits, non-authoritative; matched: {hist['commit_count']}):"  # type: ignore[index]
        )
        lines.extend(
            format_bucket_table(
                hist["months"],  # type: ignore[index]
                hist["totals"],  # type: ignore[index]
                "(no untagged heuristic fix commits in range)",
            )
        )
        hist_hotspots = format_hotspot_table(hist["hotspots_by_month"])  # type: ignore[index]
        if hist_hotspots:
            lines.append("")
            lines.append("Hotspots by month (historical heuristic):")
            lines.extend(hist_hotspots)

    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Aggregate monthly Fix-Class trailer counts and validate trailers."
    )
    parser.add_argument(
        "--repo",
        default=str(ROOT),
        help="Git repository path (default: repository root)",
    )
    parser.add_argument(
        "--rev",
        default="HEAD",
        help="Git revision or range to inspect (default: HEAD)",
    )
    parser.add_argument(
        "--since",
        default=None,
        help="Include commits on or after YYYY-MM or YYYY-MM-DD",
    )
    parser.add_argument(
        "--month",
        default=None,
        help="Include only commits in YYYY-MM",
    )
    parser.add_argument(
        "--include-historical",
        action="store_true",
        help="Heuristically classify untagged pre-ledger fix commits into a separate section",
    )
    parser.add_argument(
        "--json",
        dest="as_json",
        action="store_true",
        help="Output structured JSON report",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Exit 1 if any commit carrying a Fix-Class: trailer uses an invalid bucket",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.rev.startswith("-"):
        parser.error("--rev must not start with '-'")
    repo = Path(args.repo)
    if not repo.is_dir():
        parser.error(f"--repo path does not exist or is not a directory: {repo}")

    try:
        report = build_report(
            repo=repo,
            rev=args.rev,
            since=args.since,
            month=args.month,
            include_historical=args.include_historical,
        )
    except ValueError as error:
        parser.error(str(error))
    except RuntimeError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1

    invalid_trailers: list[dict[str, str]] = report["invalid_trailers"]  # type: ignore[assignment]

    if args.as_json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
        return 1 if (args.check and invalid_trailers) else 0

    if args.check:
        if invalid_trailers:
            for item in invalid_trailers:
                print(
                    f"FAIL: invalid Fix-Class trailer {item['value']!r} "
                    f"in {item['sha'][:12]} ({item['month']}): {item['subject']!r}; "
                    f"valid buckets: {', '.join(VALID_BUCKETS)}",
                    file=sys.stderr,
                )
            return 1
        print(
            f"PASS: 0 invalid Fix-Class trailers across {report['scanned_commits']} "
            f"scanned commits ({report['tagged_commits']} tagged, "
            f"{report['skipped_release_commits']} release commits skipped)"
        )
        return 0

    print(format_human_report(report))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
