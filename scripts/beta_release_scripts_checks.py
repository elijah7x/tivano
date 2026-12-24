#!/usr/bin/env python3
"""Offline checks for Beta and Preview release scripts, version tooling, changelog extraction,
and the .githooks/pre-push guard.

Runs strictly offline in TemporaryDirectory sandboxes with zero network access and zero
mutations to the real repository or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

BASH_SCRIPTS = (
    "scripts/version.sh",
    "scripts/ship_preview.sh",
    "scripts/ship_beta.sh",
    "scripts/publish_release.sh",
)
SH_SCRIPTS = (".githooks/pre-push",)
TRUSTED_ROOTS = (
    "1ace4966d82d98cc9681b3484c7a3710fc0a508a",
    "8a94bcdbfc1aa6a9ac9f892e4f28da8f0f0d2f9d",
)


class CheckFailure(RuntimeError):
    pass


def expect(condition: bool, message: str) -> None:
    if not condition:
        raise CheckFailure(message)


def clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", PYTHONDONTWRITEBYTECODE="1")
    for key in (
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_INDEX_FILE",
        "TIVANO_CLEANUP_REF",
        "TIVANO_CLEANUP_SHA",
        "TIVANO_HISTORY_MANIFEST",
    ):
        env.pop(key, None)
    if extra:
        env.update(extra)
    return env


def run_cmd(
    argv: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    stdin_text: str | None = None,
    timeout: int = 30,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(cwd) if cwd is not None else None,
        env=clean_env(env),
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def git_ok(
    repo: Path,
    *args: str,
    env: dict[str, str] | None = None,
    stdin_text: str | None = None,
) -> str:
    res = run_cmd(["git", "-C", str(repo), *args], env=env, stdin_text=stdin_text)
    if res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}"
        raise CheckFailure(f"git {' '.join(args)} failed in {repo}: {detail}")
    return res.stdout.strip()


def git_run(
    repo: Path,
    *args: str,
    env: dict[str, str] | None = None,
    stdin_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    return run_cmd(["git", "-C", str(repo), *args], env=env, stdin_text=stdin_text)


def read_required(rel_path: str) -> str:
    path = ROOT / rel_path
    expect(path.is_file(), f"missing required file: {rel_path}")
    return path.read_text(encoding="utf-8")


def non_comment_code(text: str) -> str:
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def sh_single_quote(value: str) -> str:
    return "'" + value.replace("'", "'\\''") + "'"


def check_shell_syntax() -> None:
    for rel_path in BASH_SCRIPTS:
        path = ROOT / rel_path
        expect(path.is_file(), f"missing script for syntax check: {rel_path}")
        res = run_cmd(["bash", "-n", str(path)])
        expect(
            res.returncode == 0,
            f"bash -n failed for {rel_path}: {res.stderr.strip() or res.stdout.strip()}",
        )
    for rel_path in SH_SCRIPTS:
        path = ROOT / rel_path
        expect(path.is_file(), f"missing script for syntax check: {rel_path}")
        res = run_cmd(["sh", "-n", str(path)])
        expect(
            res.returncode == 0,
            f"sh -n failed for {rel_path}: {res.stderr.strip() or res.stdout.strip()}",
        )
    print(f"PASS shell syntax ({len(BASH_SCRIPTS)} bash, {len(SH_SCRIPTS)} sh)")


def write_xcconfig(path: Path, marketing: str, full: str, build: int = 100) -> None:
    path.write_text(
        f"MARKETING_VERSION = {marketing}\n"
        f"TIVANO_RELEASE_VERSION = {full}\n"
        f"CURRENT_PROJECT_VERSION = {build}\n",
        encoding="utf-8",
    )


def check_version_scripts(tmp_root: Path) -> None:
    sandbox = tmp_root / "version-sandbox"
    scripts_dir = sandbox / "scripts"
    scripts_dir.mkdir(parents=True)
    for name in ("version.sh", "set_version.py", "build_number.py"):
        src = ROOT / "scripts" / name
        expect(src.is_file(), f"missing scripts/{name}")
        shutil.copy2(src, scripts_dir / name)
    shutil.copytree(ROOT / "config", sandbox / "config")

    version_sh = scripts_dir / "version.sh"
    set_version_py = scripts_dir / "set_version.py"
    release_cfg = sandbox / "config/release.xcconfig"
    preview_cfg = sandbox / "config/preview.xcconfig"
    dev_cfg = sandbox / "config/dev.xcconfig"

    def run_set(*args: str) -> subprocess.CompletedProcess[str]:
        return run_cmd([sys.executable, "-B", str(set_version_py), *args], cwd=sandbox)

    def run_version(*args: str) -> subprocess.CompletedProcess[str]:
        return run_cmd(["bash", str(version_sh), *args], cwd=sandbox)

    # 1. set_version.py release 3.2.0-beta.2
    res = run_set("release", "3.2.0-beta.2")
    expect(
        res.returncode == 0,
        f"set_version.py release 3.2.0-beta.2 failed: {res.stderr.strip() or res.stdout.strip()}",
    )
    cfg_text = release_cfg.read_text(encoding="utf-8")
    expect(
        re.search(r"^MARKETING_VERSION\s*=\s*3\.2\.0\s*$", cfg_text, re.M) is not None,
        f"expected MARKETING_VERSION = 3.2.0 in release.xcconfig, got:\n{cfg_text}",
    )
    expect(
        re.search(r"^TIVANO_RELEASE_VERSION\s*=\s*3\.2\.0-beta\.2\s*$", cfg_text, re.M) is not None,
        f"expected TIVANO_RELEASE_VERSION = 3.2.0-beta.2 in release.xcconfig, got:\n{cfg_text}",
    )
    v_full = run_version("release", "full")
    expect(
        v_full.returncode == 0 and v_full.stdout.strip() == "3.2.0-beta.2",
        f"version.sh release full expected '3.2.0-beta.2', got rc={v_full.returncode} out={v_full.stdout!r} err={v_full.stderr!r}",
    )
    v_num = run_version("release")
    expect(
        v_num.returncode == 0 and v_num.stdout.strip() == "3.2.0",
        f"version.sh release expected '3.2.0', got rc={v_num.returncode} out={v_num.stdout!r} err={v_num.stderr!r}",
    )

    # 2. set_version.py release 3.2.0-preview.1 and 3.2.0
    res = run_set("release", "3.2.0-preview.1")
    expect(
        res.returncode == 0,
        f"set_version.py release 3.2.0-preview.1 failed: {res.stderr.strip() or res.stdout.strip()}",
    )
    v_full = run_version("release", "full")
    expect(
        v_full.returncode == 0 and v_full.stdout.strip() == "3.2.0-preview.1",
        f"version.sh release full expected '3.2.0-preview.1', got rc={v_full.returncode} out={v_full.stdout!r}",
    )
    v_num = run_version("release")
    expect(
        v_num.returncode == 0 and v_num.stdout.strip() == "3.2.0",
        f"version.sh release expected '3.2.0' for preview, got rc={v_num.returncode} out={v_num.stdout!r}",
    )

    res = run_set("release", "3.2.0")
    expect(
        res.returncode == 0,
        f"set_version.py release 3.2.0 failed: {res.stderr.strip() or res.stdout.strip()}",
    )
    v_full = run_version("release", "full")
    expect(
        v_full.returncode == 0 and v_full.stdout.strip() == "3.2.0",
        f"version.sh release full expected '3.2.0', got rc={v_full.returncode} out={v_full.stdout!r}",
    )
    v_num = run_version("release")
    expect(
        v_num.returncode == 0 and v_num.stdout.strip() == "3.2.0",
        f"version.sh release expected '3.2.0' for stable, got rc={v_num.returncode} out={v_num.stdout!r}",
    )

    # 3. set_version.py rejects beta on preview/dev and invalid release beta versions
    for edition, bad_ver in (
        ("preview", "3.2.0-beta.1"),
        ("dev", "3.2.0-beta.1"),
        ("release", "3.2.0-beta.0"),
        ("release", "3.2.0-alpha.1"),
    ):
        bad = run_set(edition, bad_ver)
        expect(
            bad.returncode != 0,
            f"set_version.py {edition} {bad_ver} must fail, got exit 0 (out={bad.stdout!r})",
        )

    # 4. version.sh rejects mismatched core, beta.0, alpha.1, and -beta.1 on preview/dev
    bad_cases = (
        (release_cfg, "release", "3.2.0", "3.2.1-beta.1", "mismatched core"),
        (release_cfg, "release", "3.2.0", "3.2.0-beta.0", "zero beta number"),
        (release_cfg, "release", "3.2.0", "3.2.0-alpha.1", "unsupported alpha channel"),
        (preview_cfg, "preview", "3.2.0", "3.2.0-beta.1", "beta on preview edition"),
        (dev_cfg, "dev", "3.2.0", "3.2.0-beta.1", "beta on dev edition"),
    )
    for cfg_path, edition, marketing, full, label in bad_cases:
        write_xcconfig(cfg_path, marketing, full)
        for mode in (("full",), ()):
            bad = run_version(edition, *mode)
            expect(
                bad.returncode != 0,
                f"version.sh {edition} {' '.join(mode)} must reject {label} "
                f"({marketing} / {full}), got exit 0 (out={bad.stdout!r})",
            )

    print("PASS version.sh and set_version.py beta/preview/stable contracts")


def check_build_changelog(tmp_root: Path) -> None:
    sandbox = tmp_root / "changelog-sandbox"
    scripts_dir = sandbox / "scripts"
    scripts_dir.mkdir(parents=True)
    src = ROOT / "scripts/build_changelog.py"
    expect(src.is_file(), "missing scripts/build_changelog.py")
    shutil.copy2(src, scripts_dir / "build_changelog.py")

    (sandbox / "CHANGELOG.md").write_text(
        "# Changelog\n\n"
        "## [Unreleased]\n\n"
        "### New features\n"
        "- Pending work\n\n"
        "## [3.2.0-alpha.1] - 2026-11-30\n\n"
        "### New features\n"
        "- Unsupported alpha entry\n\n"
        "## [3.2.0-beta.2] - 2026-12-03\n\n"
        "### New features\n"
        "- Experimental beta feature\n\n"
        "## [3.2.0-preview.1] - 2026-12-02\n\n"
        "### Refinements\n"
        "- Preview polish\n\n"
        "## [3.2.0] - 2026-12-01\n\n"
        "### Bug fixes\n"
        "- Stable fix\n",
        encoding="utf-8",
    )

    script = scripts_dir / "build_changelog.py"

    def run_section(version: str) -> subprocess.CompletedProcess[str]:
        return run_cmd([sys.executable, "-B", str(script), "--section", version], cwd=sandbox)

    beta = run_section("3.2.0-beta.2")
    expect(
        beta.returncode == 0
        and "## New features" in beta.stdout
        and "- Experimental beta feature" in beta.stdout
        and "Preview polish" not in beta.stdout,
        f"build_changelog.py --section 3.2.0-beta.2 unexpected result: rc={beta.returncode} out={beta.stdout!r} err={beta.stderr!r}",
    )

    preview = run_section("3.2.0-preview.1")
    expect(
        preview.returncode == 0
        and "## Refinements" in preview.stdout
        and "- Preview polish" in preview.stdout
        and "Stable fix" not in preview.stdout,
        f"build_changelog.py --section 3.2.0-preview.1 unexpected result: rc={preview.returncode} out={preview.stdout!r} err={preview.stderr!r}",
    )

    stable = run_section("3.2.0")
    expect(
        stable.returncode == 0
        and "## Bug fixes" in stable.stdout
        and "- Stable fix" in stable.stdout,
        f"build_changelog.py --section 3.2.0 unexpected result: rc={stable.returncode} out={stable.stdout!r} err={stable.stderr!r}",
    )

    alpha = run_section("3.2.0-alpha.1")
    expect(
        alpha.returncode != 0,
        f"build_changelog.py --section 3.2.0-alpha.1 must fail, got exit 0 (out={alpha.stdout!r})",
    )

    print("PASS build_changelog.py beta/preview/stable extraction")


def check_pre_push_hook(tmp_root: Path) -> None:
    hook_source = read_required(".githooks/pre-push")

    common_raw = git_ok(ROOT, "rev-parse", "--git-common-dir")
    common_dir = Path(common_raw)
    if not common_dir.is_absolute():
        common_dir = (ROOT / common_dir).resolve()
    else:
        common_dir = common_dir.resolve()
    objects_dir = (common_dir / "objects").resolve()
    expect(objects_dir.is_dir(), f"cannot locate git objects directory at {objects_dir}")

    trusted_root = None
    for candidate in TRUSTED_ROOTS:
        if git_run(ROOT, "cat-file", "-e", f"{candidate}^{{commit}}").returncode == 0:
            trusted_root = candidate
            break
    expect(
        trusted_root is not None,
        "cannot locate any trusted sanitized root commit in local repository to exercise .githooks/pre-push",
    )
    assert trusted_root is not None

    bare = (tmp_root / "origin.git").resolve()
    local = (tmp_root / "local").resolve()
    hooks_dir = (tmp_root / "hooks").resolve()
    bare.mkdir()
    local.mkdir()
    hooks_dir.mkdir()

    git_ok(bare, "init", "--bare", "-q")
    git_ok(bare, "symbolic-ref", "HEAD", "refs/heads/main")
    git_ok(local, "init", "-q", "-b", "main")

    # Point both temp repos read-only at the real object store so synthetic commits rooted at
    # trusted_root satisfy the unmodified root-ancestry check without copying objects or touching ROOT.
    for alt_path in (
        bare / "objects/info/alternates",
        local / ".git/objects/info/alternates",
    ):
        alt_path.parent.mkdir(parents=True, exist_ok=True)
        alt_path.write_text(str(objects_dir) + "\n", encoding="utf-8")

    git_ok(local, "config", "user.name", "Beta Release Check")
    git_ok(local, "config", "user.email", "beta-release-check@example.invalid")
    git_ok(local, "config", "commit.gpgsign", "false")
    git_ok(local, "config", "tag.gpgsign", "false")
    git_ok(local, "remote", "add", "origin", str(bare))

    # Create a tiny synthetic main commit whose sole root is trusted_root, and seed bare.
    blob_main = git_ok(local, "hash-object", "-w", "--stdin", stdin_text="main-v1\n")
    tree_main = git_ok(local, "mktree", stdin_text=f"100644 blob {blob_main}\tstate.txt\n")
    main_sha = git_ok(local, "commit-tree", tree_main, "-p", trusted_root, "-m", "Synthetic main")
    git_ok(local, "update-ref", "refs/heads/main", main_sha)
    git_ok(local, "reset", "--hard", "-q", "main")
    git_ok(bare, "update-ref", "refs/internal/seed-root", trusted_root)
    git_ok(local, "push", "-q", "origin", "refs/heads/main:refs/heads/main")
    git_ok(bare, "update-ref", "-d", "refs/internal/seed-root")

    # Copy .githooks/pre-push, replacing ONLY the canonical remote URL allowlist pattern line.
    url_pattern = re.compile(
        r"^([ \t]*)https://github\.com/elijah7x/tivano[^\n]*\)\s*;;$",
        re.MULTILINE,
    )
    matches = list(url_pattern.finditer(hook_source))
    expect(
        len(matches) == 1,
        f"expected exactly 1 canonical remote URL allowlist line in .githooks/pre-push, found {len(matches)}",
    )
    indent = matches[0].group(1)
    patched_hook = (
        hook_source[: matches[0].start()]
        + f"{indent}{sh_single_quote(str(bare))}) ;;"
        + hook_source[matches[0].end() :]
    )
    hook_path = hooks_dir / "pre-push"
    hook_path.write_text(patched_hook, encoding="utf-8")
    os.chmod(hook_path, 0o755)
    git_ok(local, "config", "core.hooksPath", str(hooks_dir))

    def remote_commit_sha(ref: str) -> str | None:
        res = git_run(bare, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}")
        return res.stdout.strip() if res.returncode == 0 else None

    # 1. Initial beta push and fast-forward beta push are allowed.
    git_ok(local, "checkout", "-q", "-b", "beta", "main")
    (local / "state.txt").write_text("beta-1\n", encoding="utf-8")
    git_ok(local, "add", "state.txt")
    git_ok(local, "commit", "-q", "-m", "Beta 1")
    beta1_sha = git_ok(local, "rev-parse", "HEAD")
    push_b1 = git_run(local, "push", "origin", "refs/heads/beta:refs/heads/beta")
    expect(
        push_b1.returncode == 0 and remote_commit_sha("refs/heads/beta") == beta1_sha,
        f"initial beta push must succeed: rc={push_b1.returncode} err={push_b1.stderr.strip()}",
    )

    (local / "state.txt").write_text("beta-2\n", encoding="utf-8")
    git_ok(local, "add", "state.txt")
    git_ok(local, "commit", "-q", "-m", "Beta 2")
    beta2_sha = git_ok(local, "rev-parse", "HEAD")
    push_b2 = git_run(local, "push", "origin", "refs/heads/beta:refs/heads/beta")
    expect(
        push_b2.returncode == 0 and remote_commit_sha("refs/heads/beta") == beta2_sha,
        f"fast-forward beta push must succeed: rc={push_b2.returncode} err={push_b2.stderr.strip()}",
    )

    # 2. Non-fast-forward beta push is blocked (even with --force).
    git_ok(local, "checkout", "-q", "-b", "beta-diverged", "main")
    (local / "state.txt").write_text("beta-diverged\n", encoding="utf-8")
    git_ok(local, "add", "state.txt")
    git_ok(local, "commit", "-q", "-m", "Beta diverged")
    beta_div_sha = git_ok(local, "rev-parse", "HEAD")
    git_ok(local, "checkout", "-q", "beta")
    git_ok(local, "reset", "--hard", "-q", beta_div_sha)
    push_non_ff = git_run(local, "push", "--force", "origin", "refs/heads/beta:refs/heads/beta")
    expect(
        push_non_ff.returncode != 0 and remote_commit_sha("refs/heads/beta") == beta2_sha,
        f"non-fast-forward beta push must be blocked (rc={push_non_ff.returncode}, remote={remote_commit_sha('refs/heads/beta')})",
    )
    git_ok(local, "reset", "--hard", "-q", beta2_sha)

    beta2_tree = git_ok(local, "rev-parse", "refs/heads/beta^{tree}")

    # 3. v3.2.0-beta.2 with wrong parent (non-main single parent, and two parents) is blocked.
    wrong_parent_commit = git_ok(
        local, "commit-tree", beta2_tree, "-p", beta1_sha, "-m", "Wrong parent beta"
    )
    git_ok(local, "tag", "-a", "v3.2.0-beta.2", wrong_parent_commit, "-m", "Tivano 3.2.0 Beta 2")
    push_bad_parent = git_run(local, "push", "origin", "refs/tags/v3.2.0-beta.2")
    expect(
        push_bad_parent.returncode != 0 and remote_commit_sha("refs/tags/v3.2.0-beta.2") is None,
        "v3.2.0-beta.2 with non-main parent must be blocked",
    )
    git_ok(local, "tag", "-d", "v3.2.0-beta.2")

    two_parent_commit = git_ok(
        local, "commit-tree", beta2_tree, "-p", main_sha, "-p", beta2_sha, "-m", "Two parent beta"
    )
    git_ok(local, "tag", "-a", "v3.2.0-beta.2", two_parent_commit, "-m", "Tivano 3.2.0 Beta 2")
    push_two_parents = git_run(local, "push", "origin", "refs/tags/v3.2.0-beta.2")
    expect(
        push_two_parents.returncode != 0 and remote_commit_sha("refs/tags/v3.2.0-beta.2") is None,
        "v3.2.0-beta.2 with two parents must be blocked",
    )
    git_ok(local, "tag", "-d", "v3.2.0-beta.2")

    # 4. v3.2.0-beta.2 with wrong tree is blocked.
    wrong_tree_commit = git_ok(
        local, "commit-tree", tree_main, "-p", main_sha, "-m", "Wrong tree beta"
    )
    git_ok(local, "tag", "-a", "v3.2.0-beta.2", wrong_tree_commit, "-m", "Tivano 3.2.0 Beta 2")
    push_bad_tree = git_run(local, "push", "origin", "refs/tags/v3.2.0-beta.2")
    expect(
        push_bad_tree.returncode != 0 and remote_commit_sha("refs/tags/v3.2.0-beta.2") is None,
        "v3.2.0-beta.2 with wrong tree must be blocked",
    )
    git_ok(local, "tag", "-d", "v3.2.0-beta.2")

    # 5. Synthetic single-parent v3.2.0-beta.2 matching beta^{tree} and parent main is allowed.
    good_beta_commit = git_ok(
        local, "commit-tree", beta2_tree, "-p", main_sha, "-m", "Tivano 3.2.0 Beta 2"
    )
    git_ok(local, "tag", "-a", "v3.2.0-beta.2", good_beta_commit, "-m", "Tivano 3.2.0 Beta 2")
    push_good_tag = git_run(local, "push", "origin", "refs/tags/v3.2.0-beta.2")
    expect(
        push_good_tag.returncode == 0
        and remote_commit_sha("refs/tags/v3.2.0-beta.2") == good_beta_commit,
        f"valid synthetic v3.2.0-beta.2 push must succeed: rc={push_good_tag.returncode} err={push_good_tag.stderr.strip()}",
    )

    # 6. v3.2.0-beta.0 is blocked even with valid parent/tree.
    git_ok(local, "tag", "-a", "v3.2.0-beta.0", good_beta_commit, "-m", "Tivano 3.2.0 Beta 0")
    push_beta_zero = git_run(local, "push", "origin", "refs/tags/v3.2.0-beta.0")
    expect(
        push_beta_zero.returncode != 0 and remote_commit_sha("refs/tags/v3.2.0-beta.0") is None,
        "v3.2.0-beta.0 must be blocked",
    )

    # 7. Deleting refs/heads/beta is allowed ONLY with exact TIVANO_CLEANUP_REF and TIVANO_CLEANUP_SHA.
    for label, env_override in (
        ("without cleanup vars", None),
        ("with wrong SHA", {"TIVANO_CLEANUP_REF": "refs/heads/beta", "TIVANO_CLEANUP_SHA": main_sha}),
        ("with wrong ref", {"TIVANO_CLEANUP_REF": "refs/heads/preview", "TIVANO_CLEANUP_SHA": beta2_sha}),
    ):
        del_bad = git_run(local, "push", "origin", ":refs/heads/beta", env=env_override)
        expect(
            del_bad.returncode != 0 and remote_commit_sha("refs/heads/beta") == beta2_sha,
            f"deleting refs/heads/beta {label} must be blocked",
        )

    del_ok = git_run(
        local,
        "push",
        "origin",
        ":refs/heads/beta",
        env={"TIVANO_CLEANUP_REF": "refs/heads/beta", "TIVANO_CLEANUP_SHA": beta2_sha},
    )
    expect(
        del_ok.returncode == 0 and remote_commit_sha("refs/heads/beta") is None,
        f"deleting refs/heads/beta with exact cleanup ref+SHA must succeed: rc={del_ok.returncode} err={del_ok.stderr.strip()}",
    )

    # 8. A valid beta tag may carry 4.0-only paths; main and a stable tag may not.
    feature = local / "Tivano/App/Workspace/WorkspaceCenter.swift"
    feature.parent.mkdir(parents=True)
    feature.write_text("final class WorkspaceCenter {}\n", encoding="utf-8")
    git_ok(local, "add", "-A")
    git_ok(local, "commit", "-q", "-m", "4.0 feature")
    feature_commit = git_ok(
        local, "commit-tree", "refs/heads/beta^{tree}", "-p", main_sha, "-m", "Tivano 4.0.0 Beta 1"
    )
    git_ok(local, "tag", "-a", "v4.0.0-beta.1", feature_commit, "-m", "Tivano 4.0.0 Beta 1")
    push_feature_tag = git_run(local, "push", "origin", "refs/tags/v4.0.0-beta.1")
    expect(
        push_feature_tag.returncode == 0
        and remote_commit_sha("refs/tags/v4.0.0-beta.1") == feature_commit,
        f"beta tag carrying 4.0-only paths must succeed: rc={push_feature_tag.returncode} err={push_feature_tag.stderr.strip()}",
    )

    def expect_main_leak_blocked(commit: str, leaked: str, label: str) -> None:
        git_ok(local, "update-ref", "refs/heads/main", commit)
        push = git_run(local, "push", "origin", "refs/heads/main:refs/heads/main")
        git_ok(local, "update-ref", "refs/heads/main", main_sha)
        expect(
            push.returncode != 0 and leaked in push.stderr and remote_commit_sha("refs/heads/main") == main_sha,
            f"{label} must be blocked and name {leaked}: rc={push.returncode} err={push.stderr.strip()}",
        )

    expect_main_leak_blocked(
        feature_commit, "Tivano/App/Workspace/WorkspaceCenter.swift", "main carrying 4.0-only paths"
    )

    # 9. A glob in the pushed list matches the pushed tree and is never expanded by the shell against
    # the checkout: an unrelated local file that fits the glob must not hide the leaked one.
    git_ok(local, "checkout", "-q", "-B", "glob-leak", main_sha)
    (local / "config").mkdir()
    (local / "config/beta-only-paths.txt").write_text("Tivano/Core/Hyper*.swift\n", encoding="utf-8")
    leaked_file = local / "Tivano/Core/HyperLeaked.swift"
    leaked_file.parent.mkdir(parents=True)
    leaked_file.write_text("enum HyperLeaked {}\n", encoding="utf-8")
    git_ok(local, "add", "-A")
    git_ok(local, "commit", "-q", "-m", "Glob leak")
    glob_commit = git_ok(local, "rev-parse", "HEAD")
    leaked_file.unlink()
    (local / "Tivano/Core/HyperLocal.swift").write_text("enum HyperLocal {}\n", encoding="utf-8")
    expect_main_leak_blocked(glob_commit, "Tivano/Core/HyperLeaked.swift", "main carrying a glob-listed path")

    print("PASS .githooks/pre-push beta branch, synthetic tag, 4.0-only path, and cleanup rules")


def check_publish_and_ship_guardrails() -> None:
    publish_text = read_required("scripts/publish_release.sh")
    publish_code = non_comment_code(publish_text)

    expect(
        re.search(r"(?:-beta\\\.|\((?:preview\|beta|beta\|preview)\)|\*-beta\.)", publish_code) is not None,
        "scripts/publish_release.sh must handle -beta.N prerelease versions",
    )
    expect(
        re.search(r"TITLE=.*Tivano", publish_code) is not None
        and re.search(r"=\s*[^\n]*Beta", publish_code) is not None,
        "scripts/publish_release.sh must format Beta release titles",
    )
    for flag in ("--prerelease", "--prerelease=true", "--latest=false"):
        expect(
            flag in publish_code,
            f"scripts/publish_release.sh missing prerelease flag {flag!r}",
        )
    for marker in (
        "(.parents | length) == 1",
        ".parents[0].sha == $main",
        ".tree.sha == $tree",
        "refs/heads/",
        "^{tree}",
    ):
        expect(
            marker in publish_code,
            f"scripts/publish_release.sh missing prerelease commit verification marker {marker!r}",
        )
    expect(
        re.search(r"\bbeta\b", publish_code) is not None,
        "scripts/publish_release.sh must reference beta branch/channel",
    )
    expect(
        re.search(r"\bif\s+[^\n]*\n(?:[^\n]*\n){0,4}[^\n]*release_credits\.py", publish_code) is not None,
        "scripts/publish_release.sh must guard release_credits.py for stable releases only",
    )

    feed_pos = publish_code.find("publish_update_feed.py")
    mirror_pos = publish_code.find("publish_update_mirror.py")
    expect(feed_pos >= 0, "scripts/publish_release.sh must retain publish_update_feed.py for stable releases")
    expect(mirror_pos >= 0, "scripts/publish_release.sh must retain publish_update_mirror.py for stable releases")
    earliest_feed = min(feed_pos, mirror_pos)
    published_pos = publish_code.find("Published:")
    expect(
        0 <= published_pos < earliest_feed,
        "scripts/publish_release.sh must log Published: before update feed/mirror steps",
    )
    early_exit_segment = publish_code[published_pos:earliest_feed]
    expect(
        re.search(r"\bif\b[\s\S]*\bexit\s+0\b", early_exit_segment) is not None,
        "scripts/publish_release.sh must exit 0 for prereleases before publish_update_feed.py / publish_update_mirror.py",
    )

    ship_beta_text = read_required("scripts/ship_beta.sh")
    ship_beta_code = non_comment_code(ship_beta_text)

    expect(
        re.search(r"git\s+branch\s+--show-current[^\n]*=\s*['\"]?beta['\"]?", ship_beta_code) is not None,
        "scripts/ship_beta.sh must require running from local branch beta",
    )
    expect(
        "git status --porcelain" in ship_beta_code,
        "scripts/ship_beta.sh must require a clean checkout",
    )
    expect(
        "scripts/version.sh release full" in ship_beta_code,
        "scripts/ship_beta.sh must read full release version via scripts/version.sh release full",
    )
    expect(
        re.search(r"-beta\\\.[^\n]*\[1-9\]\[0-9\]\*", ship_beta_code) is not None,
        "scripts/ship_beta.sh must validate X.Y.Z-beta.N",
    )
    expect(
        re.search(r"TITLE=.*Tivano.*Beta", ship_beta_code) is not None,
        "scripts/ship_beta.sh must build Tivano X.Y.Z Beta N title",
    )
    expect(
        "HEAD^{tree}" in ship_beta_code
        and re.search(r"git\s+commit-tree\b[^\n]*-p\s+\"?\$REMOTE_MAIN\"?", ship_beta_code) is not None,
        "scripts/ship_beta.sh must create a single-parent commit-tree from HEAD^{tree} onto remote main",
    )
    expect(
        re.search(r"git\s+push\s+origin\s+\"?refs/tags/\$TAG\"?", ship_beta_code) is not None,
        "scripts/ship_beta.sh must push only refs/tags/$TAG",
    )
    for segment in re.split(r"\n|\|\||&&|;", ship_beta_code):
        if re.search(r"\bgit\s+push\b", segment):
            expect(
                "refs/heads/" not in segment and not re.search(r"\b(?:main|beta|preview)\b", segment),
                f"scripts/ship_beta.sh must push only tags, not branches: {segment.strip()!r}",
            )
    expect(
        "scripts/publish_release.sh" in ship_beta_code,
        "scripts/ship_beta.sh must delegate GitHub release publication to scripts/publish_release.sh",
    )
    for forbidden in (
        "publish_update_feed.py",
        "publish_update_mirror.py",
        "install_app.sh",
        "package_local.sh",
    ):
        expect(
            forbidden not in ship_beta_code,
            f"scripts/ship_beta.sh must not invoke {forbidden}",
        )
    expect(
        "github-only" in ship_beta_text.lower() and "prerelease" in ship_beta_text.lower(),
        "scripts/ship_beta.sh must document GitHub-only prerelease behavior",
    )
    expect(
        re.search(r"-preview\\\.", ship_beta_code) is None
        and "refs/heads/preview" not in ship_beta_code
        and re.search(r"git\s+branch\s+--show-current[^\n]*preview", ship_beta_code) is None,
        "scripts/ship_beta.sh must not contain leftover preview branch/tag checks",
    )
    release_pos = ship_beta_code.find("scripts/release.sh")
    changelog_pos = ship_beta_code.find("scripts/build_changelog.py --section")
    heading_pos = ship_beta_code.find("^## (New features|Bug fixes|Refinements)")
    expect(
        0 <= changelog_pos < release_pos and 0 <= heading_pos < release_pos,
        "scripts/ship_beta.sh must validate build_changelog.py output and required headings before scripts/release.sh",
    )

    print("PASS publish_release.sh and ship_beta.sh beta/prerelease/GitHub-only guard rails")


def check_ship_beta_preflight_notes(tmp_root: Path) -> None:
    remote_dir = tmp_root / "ship-beta-remote.git"
    work_dir = tmp_root / "ship-beta-work"
    for argv in (
        ["git", "init", "--bare", "--initial-branch=main", str(remote_dir)],
        ["git", "init", "--initial-branch=main", str(work_dir)],
    ):
        res = run_cmd(argv, cwd=tmp_root)
        expect(res.returncode == 0, f"{argv} failed: {res.stderr}")
    for argv in (
        ["git", "config", "user.name", "Test User"],
        ["git", "config", "user.email", "test@example.com"],
        ["git", "remote", "add", "origin", str(remote_dir)],
    ):
        res = run_cmd(argv, cwd=work_dir)
        expect(res.returncode == 0, f"{argv} failed: {res.stderr}")

    scripts_dir = work_dir / "scripts"
    config_dir = work_dir / "config"
    scripts_dir.mkdir(parents=True)
    config_dir.mkdir(parents=True)
    for name in ("ship_beta.sh", "version.sh", "build_changelog.py", "release_line_checks.py"):
        dst = scripts_dir / name
        shutil.copy2(ROOT / "scripts" / name, dst)
        dst.chmod(0o755)

    # Only a 4.0-line tree gets as far as its notes.
    gate = Path("Tivano/Core/Models/Workspace.swift")
    (work_dir / gate).parent.mkdir(parents=True)
    # Written here, so the check runs on the stable line too, which has no such file.
    (work_dir / gate).write_text(
        """enum WorkspaceFeature {
    static func isAvailable(edition: AppEdition, version: String) -> Bool {
        edition != .release || version.contains("-beta.")
    }
}
""",
        encoding="utf-8",
    )

    marker = work_dir / "release-called"
    fake_release = scripts_dir / "release.sh"
    fake_release.write_text(
        f"#!/bin/bash\nset -euo pipefail\ntouch {str(marker)!r}\nexit 99\n",
        encoding="utf-8",
    )
    fake_release.chmod(0o755)

    (config_dir / "release.xcconfig").write_text(
        "MARKETING_VERSION = 4.0.0\nTIVANO_RELEASE_VERSION = 4.0.0-beta.1\nCURRENT_PROJECT_VERSION = 75\n",
        encoding="utf-8",
    )
    (work_dir / "CHANGELOG.md").write_text(
        "# Changelog\n\n## [4.0.0-beta.1] - 2026-12-03\n\n- Plain bullet without required heading\n",
        encoding="utf-8",
    )
    for argv in (
        ["git", "add", "."],
        ["git", "commit", "-m", "Initial"],
        ["git", "push", "-u", "origin", "main"],
        ["git", "checkout", "-b", "beta"],
    ):
        res = run_cmd(argv, cwd=work_dir)
        expect(res.returncode == 0, f"{argv} failed: {res.stderr}")

    bad = run_cmd(["bash", str(scripts_dir / "ship_beta.sh")], cwd=work_dir)
    combined = bad.stdout + bad.stderr
    expect(bad.returncode != 0, f"ship_beta.sh unexpectedly succeeded with headingless changelog: {combined!r}")
    expect(
        "New features" in combined and "Bug fixes" in combined and "Refinements" in combined,
        f"ship_beta.sh should report missing required changelog headings, got: {combined!r}",
    )
    expect(not marker.exists(), "ship_beta.sh invoked scripts/release.sh despite invalid changelog headings")
    tags = run_cmd(["git", "tag", "-l"], cwd=work_dir).stdout.strip()
    expect(tags == "", f"ship_beta.sh created tag despite invalid changelog headings: {tags!r}")
    print("PASS ship_beta.sh rejects headingless beta changelog before build or tag")


def main() -> int:
    try:
        check_shell_syntax()
        with tempfile.TemporaryDirectory(prefix="tivano-beta-release-checks-") as tmp:
            tmp_root = Path(tmp)
            check_version_scripts(tmp_root)
            check_build_changelog(tmp_root)
            check_pre_push_hook(tmp_root)
            check_ship_beta_preflight_notes(tmp_root)
        check_publish_and_ship_guardrails()
    except CheckFailure as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    print("PASS beta_release_scripts_checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
