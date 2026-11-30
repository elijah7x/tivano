#!/usr/bin/env python3
"""Offline checks for scripts/fix_ledger.py and real-repo Fix-Class trailer validation."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[1]
FIX_LEDGER = REPO_ROOT / "scripts" / "fix_ledger.py"

EXPECTED_BUCKETS = ["render", "lifecycle", "vendor", "storage", "checks", "other"]


class CheckFailure(RuntimeError):
    pass


def expect(condition: bool, message: str) -> None:
    if not condition:
        raise CheckFailure(message)


def clean_git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", PYTHONDONTWRITEBYTECODE="1")
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"):
        env.pop(key, None)
    if extra:
        env.update(extra)
    return env


def run_git(repo: Path, *args: str, env_extra: dict[str, str] | None = None) -> str:
    result = subprocess.run(
        ["git", "-C", str(repo), *args],
        env=clean_git_env(env_extra),
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=30,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
        raise CheckFailure(f"git {' '.join(args)} failed in {repo}: {detail}")
    return result.stdout.strip()


def run_ledger(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-B", str(FIX_LEDGER), *args],
        cwd=REPO_ROOT,
        env=clean_git_env(),
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=60,
    )


def make_commit(
    repo: Path,
    iso_date: str,
    subject: str,
    body: str,
    files: dict[str, str],
) -> str:
    for rel_path, content in files.items():
        target = repo / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    run_git(repo, "add", *files.keys())
    message = f"{subject}\n\n{body}" if body else subject
    date_env = {
        "GIT_AUTHOR_DATE": iso_date,
        "GIT_COMMITTER_DATE": iso_date,
    }
    run_git(repo, "commit", "-q", "-m", message, env_extra=date_env)
    return run_git(repo, "rev-parse", "HEAD")


def test_temporary_repo() -> None:
    with tempfile.TemporaryDirectory(prefix="fix-ledger-checks-") as tmpdir:
        repo = Path(tmpdir) / "repo"
        repo.mkdir()
        run_git(repo, "init", "-q")
        run_git(repo, "config", "user.name", "Fix Ledger Test")
        run_git(repo, "config", "user.email", "fix-ledger-test@example.com")
        run_git(repo, "config", "commit.gpgsign", "false")

        # 2026-09: pre-ledger untagged fix, untagged non-fix, and a release commit to skip.
        make_commit(
            repo,
            "2026-09-10T10:00:00+00:00",
            "Fix blank timeline height on thread switch",
            "",
            {"Tivano/App/Views/Chat/ThreadTimeline.swift": "// v1\n"},
        )
        make_commit(
            repo,
            "2026-09-15T10:00:00+00:00",
            "Add release checklist notes",
            "",
            {"docs/notes.md": "# Notes\n"},
        )
        make_commit(
            repo,
            "2026-09-20T10:00:00+00:00",
            "Prepare Tivano 3.0.40",
            "Release prep commit.",
            {"CHANGELOG.md": "## [3.0.40]\n"},
        )

        # 2026-10: valid Fix-Class trailers covering render, lifecycle, vendor, storage + hotspots.
        make_commit(
            repo,
            "2026-10-05T10:00:00+00:00",
            "Fix timeline scroll jump after resize",
            "Fix-Class: render",
            {"Tivano/App/Views/Chat/ThreadTimeline.swift": "// v2\n"},
        )
        make_commit(
            repo,
            "2026-10-12T10:00:00+00:00",
            "Fix Hydra head queue stall",
            "Ensure busy put-back wakes the queue.\n\nfix-class: LIFECYCLE",
            {
                "Tivano/App/Runtime/ThreadRuntime.swift": "// runtime v1\n",
                "Tivano/App/AppModel+Hydra.swift": "// hydra v1\n",
            },
        )
        make_commit(
            repo,
            "2026-10-18T10:00:00+00:00",
            "Fix Kimi ACP reconnect race",
            "Fix-Class: vendor",
            {"Tivano/Services/Providers/ACPSession.swift": "// acp v1\n"},
        )
        make_commit(
            repo,
            "2026-10-25T10:00:00+00:00",
            "Fix library backup rotation order",
            "Fix-Class: storage",
            {"Tivano/Services/Store/Storage.swift": "// storage v1\n"},
        )

        # 2026-11: remaining valid buckets (checks, other), second Hydra lifecycle fix,
        # plus an untagged fix to verify historical_heuristic stays separate.
        make_commit(
            repo,
            "2026-11-02T10:00:00+00:00",
            "Fix verify timeout cleanup",
            "Fix-Class: checks",
            {"scripts/verify.py": "# verify v1\n"},
        )
        make_commit(
            repo,
            "2026-11-08T10:00:00+00:00",
            "Fix CLI help flag formatting",
            "Fix-Class: other",
            {"TivanoCLI/main.swift": "// cli v1\n"},
        )
        make_commit(
            repo,
            "2026-11-15T10:00:00+00:00",
            "Fix Hydra retry accounting",
            "Fix-Class: lifecycle",
            {"Tivano/App/AppModel+Hydra2.swift": "// hydra2 v1\n"},
        )
        make_commit(
            repo,
            "2026-11-20T10:00:00+00:00",
            "Fix Kimi wire tail fallback",
            "",
            {"Tivano/Services/Providers/ACPSession+Kimi.swift": "// kimi v1\n"},
        )

        # 1. Default human-readable monthly table.
        table_res = run_ledger("--repo", str(repo))
        expect(table_res.returncode == 0, f"default table failed: {table_res.stderr}")
        for token in ("2026-10", "2026-11", "TOTAL", "ThreadRuntime.swift", "Hydra"):
            expect(token in table_res.stdout, f"expected {token!r} in human output:\n{table_res.stdout}")
        expect(
            "Historical heuristic" not in table_res.stdout,
            "historical heuristic section should not appear without --include-historical",
        )

        # 2. Structured JSON across all 6 buckets and hotspot attribution.
        json_res = run_ledger("--repo", str(repo), "--json")
        expect(json_res.returncode == 0, f"--json failed: {json_res.stderr}")
        data = json.loads(json_res.stdout)
        expect(data["valid_buckets"] == EXPECTED_BUCKETS, f"unexpected valid_buckets: {data['valid_buckets']}")
        expect(data["valid"] is True, f"expected valid=True, got {data['valid']}")
        expect(data["invalid_trailers"] == [], f"expected no invalid trailers, got {data['invalid_trailers']}")
        expect(data["skipped_release_commits"] == 1, f"expected 1 skipped release commit, got {data['skipped_release_commits']}")
        expect(data["tagged_commits"] == 7, f"expected 7 tagged commits, got {data['tagged_commits']}")
        expect("historical_heuristic" not in data, "historical_heuristic should be omitted by default")
        expect(list(data["months"].keys()) == ["2026-10", "2026-11"], f"unexpected months: {data['months']}")
        expect(
            data["months"]["2026-10"]
            == {"render": 1, "lifecycle": 1, "vendor": 1, "storage": 1, "checks": 0, "other": 0, "total": 4},
            f"unexpected 2026-10 counts: {data['months']['2026-10']}",
        )
        expect(
            data["months"]["2026-11"]
            == {"render": 0, "lifecycle": 1, "vendor": 0, "storage": 0, "checks": 1, "other": 1, "total": 3},
            f"unexpected 2026-11 counts: {data['months']['2026-11']}",
        )
        expect(
            data["totals"]
            == {"render": 1, "lifecycle": 2, "vendor": 1, "storage": 1, "checks": 1, "other": 1, "total": 7},
            f"unexpected totals: {data['totals']}",
        )

        # Hotspot attribution verification (Stage 2 gate inputs).
        hotspots_oct = data["hotspots_by_month"]["2026-10"]
        expect(hotspots_oct["ThreadRuntime.swift"]["lifecycle"] == 1, f"bad ThreadRuntime Oct: {hotspots_oct}")
        expect(hotspots_oct["Hydra"]["lifecycle"] == 1, f"bad Hydra Oct: {hotspots_oct}")
        expect(hotspots_oct["ThreadTimeline.swift"]["render"] == 1, f"bad ThreadTimeline Oct: {hotspots_oct}")
        expect(hotspots_oct["ACPSession.swift"]["vendor"] == 1, f"bad ACPSession Oct: {hotspots_oct}")
        expect(hotspots_oct["Storage.swift"]["storage"] == 1, f"bad Storage Oct: {hotspots_oct}")
        hotspots_nov = data["hotspots_by_month"]["2026-11"]
        expect(hotspots_nov["Hydra"]["lifecycle"] == 1, f"bad Hydra Nov: {hotspots_nov}")
        expect(data["hotspots_totals"]["Hydra"]["lifecycle"] == 2, f"bad Hydra totals: {data['hotspots_totals']}")

        # 3. --month filtering.
        month_res = run_ledger("--repo", str(repo), "--month", "2026-10", "--json")
        expect(month_res.returncode == 0, f"--month failed: {month_res.stderr}")
        month_data = json.loads(month_res.stdout)
        expect(list(month_data["months"].keys()) == ["2026-10"], f"unexpected --month keys: {month_data['months']}")
        expect(month_data["tagged_commits"] == 4, f"expected 4 tagged commits in 2026-10: {month_data}")
        expect(month_data["totals"]["total"] == 4, f"expected total=4 in 2026-10: {month_data['totals']}")

        # 4. --since filtering.
        since_res = run_ledger("--repo", str(repo), "--since", "2026-11", "--json")
        expect(since_res.returncode == 0, f"--since failed: {since_res.stderr}")
        since_data = json.loads(since_res.stdout)
        expect(list(since_data["months"].keys()) == ["2026-11"], f"unexpected --since keys: {since_data['months']}")
        expect(since_data["totals"]["total"] == 3, f"expected total=3 since 2026-11: {since_data['totals']}")

        # 5. --include-historical keeps authoritative counts primary and separate.
        hist_res = run_ledger("--repo", str(repo), "--include-historical", "--json")
        expect(hist_res.returncode == 0, f"--include-historical failed: {hist_res.stderr}")
        hist_data = json.loads(hist_res.stdout)
        expect(hist_data["months"] == data["months"], "authoritative months must not change with --include-historical")
        expect(hist_data["totals"] == data["totals"], "authoritative totals must not change with --include-historical")
        expect("historical_heuristic" in hist_data, "expected historical_heuristic section")
        hist = hist_data["historical_heuristic"]
        expect(hist["commit_count"] == 2, f"expected 2 historical heuristic commits, got {hist}")
        expect(hist["months"]["2026-09"]["render"] == 1, f"expected 2026-09 render heuristic: {hist['months']}")
        expect(hist["months"]["2026-11"]["vendor"] == 1, f"expected 2026-11 vendor heuristic: {hist['months']}")
        expect(
            hist["hotspots_by_month"]["2026-09"]["ThreadTimeline.swift"]["render"] == 1,
            f"expected historical hotspot attribution for ThreadTimeline.swift: {hist['hotspots_by_month']}",
        )

        # 6. --check passes on clean repo.
        clean_check = run_ledger("--repo", str(repo), "--check")
        expect(clean_check.returncode == 0, f"--check failed on clean repo: {clean_check.stderr}")
        expect("PASS" in clean_check.stdout, f"expected PASS in clean --check output: {clean_check.stdout}")

        # 7. Negative control: invalid 'Fix-Class: bogus' trailer must be rejected by --check.
        bad_sha = make_commit(
            repo,
            "2026-11-25T10:00:00+00:00",
            "Fix something with an invalid trailer",
            "Fix-Class: bogus",
            {"Tivano/App/AppModel.swift": "// app v1\n"},
        )
        bad_check = run_ledger("--repo", str(repo), "--check")
        expect(bad_check.returncode == 1, f"negative control FAILED: --check exited {bad_check.returncode} instead of 1")
        combined_err = bad_check.stderr + bad_check.stdout
        expect("bogus" in combined_err, f"expected 'bogus' in --check failure output: {combined_err}")
        expect(bad_sha[:12] in combined_err, f"expected bad commit sha in --check failure output: {combined_err}")

        bad_json = run_ledger("--repo", str(repo), "--check", "--json")
        expect(bad_json.returncode == 1, f"negative control FAILED: --check --json exited {bad_json.returncode}")
        bad_data = json.loads(bad_json.stdout)
        expect(bad_data["valid"] is False, f"expected valid=False in --check --json: {bad_data}")
        expect(len(bad_data["invalid_trailers"]) == 1, f"expected 1 invalid trailer: {bad_data['invalid_trailers']}")
        expect(bad_data["invalid_trailers"][0]["value"] == "bogus", f"unexpected invalid value: {bad_data['invalid_trailers']}")

        # Negative control 2: empty Fix-Class: trailer is also rejected.
        make_commit(
            repo,
            "2026-11-26T10:00:00+00:00",
            "Fix something with an empty trailer",
            "Fix-Class:",
            {"Tivano/App/AppModel.swift": "// app v2\n"},
        )
        empty_json = run_ledger("--repo", str(repo), "--check", "--json")
        expect(empty_json.returncode == 1, f"negative control FAILED on empty trailer: exited {empty_json.returncode}")
        empty_data = json.loads(empty_json.stdout)
        expect(len(empty_data["invalid_trailers"]) == 2, f"expected 2 invalid trailers: {empty_data['invalid_trailers']}")


def test_real_repository() -> None:
    real_check = run_ledger("--repo", str(REPO_ROOT), "--check")
    expect(
        real_check.returncode == 0,
        f"real repository --check failed (exit {real_check.returncode}): {real_check.stderr or real_check.stdout}",
    )
    real_json = run_ledger("--repo", str(REPO_ROOT), "--json")
    expect(real_json.returncode == 0, f"real repository --json failed: {real_json.stderr}")
    data = json.loads(real_json.stdout)
    expect(data["valid"] is True, f"real repository reported invalid trailers: {data['invalid_trailers']}")
    expect(data["valid_buckets"] == EXPECTED_BUCKETS, f"unexpected valid_buckets on real repo: {data['valid_buckets']}")


def main() -> int:
    try:
        expect(FIX_LEDGER.is_file(), f"missing {FIX_LEDGER}")
        test_temporary_repo()
        test_real_repository()
    except CheckFailure as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    print("PASS: fix_ledger_checks (temp repo buckets, filters, hotspots, historical separation, negative controls, real repo)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
