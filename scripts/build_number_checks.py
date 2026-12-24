#!/usr/bin/env python3
"""Release build numbers stay one strictly increasing counter across Stable, Beta and Preview.

Regression: 3.3.0 shipped as build 81, below 3.2.3-beta.4's 84 and equal to beta.1's 81,
because beta builds were taken on the beta branch and tagged on commits outside main, and
`set_version.py release` only added one to main's own file. Runs in a throwaway repository
laid out like the real one (prerelease tags on commits outside every branch, an in-flight beta
branch, an origin holding tags the local repository lacks, unrelated tags and branches) and
checks that:

1. `set_version.py release` takes the build after every public tag and main/beta/preview
   branch (local or origin), ignoring other tags, task branches and other remotes;
2. Dev and Preview editions keep their own counters;
3. a copied tree without its own Git history keeps the plain +1, never borrowing a parent
   repository's tags;
4. `build_number.py check` fails for a build at or below any published tag (except the one
   being republished), `--fetch` sees origin's prerelease tags, and `--dmg` fails when the disk
   image carries another build than the checkout;
5. `ship.sh`, finding its untagged Prepare overtaken by a newer published build, commits a new
   `Prepare Tivano X.Y.Z` with the next build and builds that, and a rerun accepts it (run for
   real in a sandbox with a stub `release.sh`);
6. `release.sh` checks before archiving, `ship_beta.sh` and `ship_preview.sh` recheck against
   their disk image just before tagging, and `publish_release.sh` checks every tag that is not
   yet public, even one an earlier run left locally.

Only local temporary repositories are used; nothing reaches the network.
"""
from __future__ import annotations

import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


def expect(condition: bool, message: str) -> None:
    if not condition:
        fail(message)


ENV = {
    **{key: value for key, value in os.environ.items() if not key.startswith("GIT_")},
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Build Check",
    "GIT_AUTHOR_EMAIL": "build-check@example.invalid",
    "GIT_COMMITTER_NAME": "Build Check",
    "GIT_COMMITTER_EMAIL": "build-check@example.invalid",
    "GIT_TERMINAL_PROMPT": "0",
}


def run(args: list[str], cwd: Path, ok: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(args, cwd=cwd, env=ENV, capture_output=True, text=True, timeout=30)
    if ok and result.returncode != 0:
        fail(f"{' '.join(args)} exited {result.returncode}: {(result.stderr or result.stdout).strip()}")
    return result


def git(repo: Path, *args: str) -> str:
    return run(["git", *args], repo).stdout.strip()


def write_release(repo: Path, build: int, marketing: str = "3.2.2", full: str = "$(MARKETING_VERSION)") -> None:
    (repo / "config/release.xcconfig").write_text(
        f"MARKETING_VERSION = {marketing}\nTIVANO_RELEASE_VERSION = {full}\n"
        f"CURRENT_PROJECT_VERSION = {build}\n\nDEVELOPMENT_TEAM = ABCDE12345\n",
        encoding="utf-8",
    )


def file_build(repo: Path, edition: str = "release") -> int:
    text = (repo / f"config/{edition}.xcconfig").read_text(encoding="utf-8")
    match = re.search(r"^CURRENT_PROJECT_VERSION\s*=\s*(\d+)\s*$", text, re.M)
    expect(match is not None, f"{edition}.xcconfig lost CURRENT_PROJECT_VERSION:\n{text}")
    return int(match[1])


def side_commit(repo: Path, build: int, message: str) -> str:
    """A commit off main carrying `build`, outside every branch, as ship_beta.sh makes them."""
    write_release(repo, build, "3.2.3", "3.2.3-beta.1")
    git(repo, "add", "config/release.xcconfig")
    tree = git(repo, "write-tree")
    commit = git(repo, "commit-tree", tree, "-p", "HEAD", "-m", message)
    git(repo, "reset", "-q", "--hard", "HEAD")
    return commit


def set_version(repo: Path, edition: str, version: str) -> str:
    result = run([sys.executable, "-B", str(repo / "scripts/set_version.py"), edition, version], repo, ok=False)
    expect(result.returncode == 0,
           f"set_version.py {edition} {version} failed: {(result.stderr or result.stdout).strip()}")
    return result.stdout.strip()


def check(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return run([sys.executable, "-B", str(repo / "scripts/build_number.py"), "check", *args], repo, ok=False)


def make_repo(base: Path) -> Path:
    repo = base / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / "config").mkdir()
    for name in ("set_version.py", "build_number.py"):
        source = ROOT / "scripts" / name
        expect(source.is_file(), f"missing scripts/{name}")
        shutil.copy2(source, repo / "scripts" / name)
    write_release(repo, 80)
    (repo / "config/dev.xcconfig").write_text(
        "MARKETING_VERSION = 3.3.0\nTIVANO_RELEASE_VERSION = $(MARKETING_VERSION)\nCURRENT_PROJECT_VERSION = 10\n",
        encoding="utf-8")
    (repo / "config/preview.xcconfig").write_text(
        "MARKETING_VERSION = 3.0.0\nTIVANO_RELEASE_VERSION = 3.0.0-preview.1\nCURRENT_PROJECT_VERSION = 20\n",
        encoding="utf-8")
    run(["git", "init", "-q", "-b", "main", str(repo)], base)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "Prepare Tivano 3.2.2")
    git(repo, "tag", "-a", "v3.2.2", "-m", "Tivano 3.2.2")
    return repo


def check_allocation(repo: Path) -> None:
    # Published betas on commits outside every branch, like the real v3.2.3-beta.N tags.
    for number, build in ((1, 81), (4, 84)):
        commit = side_commit(repo, build, f"Tivano 3.2.3 Beta {number}")
        git(repo, "tag", "-a", f"v3.2.3-beta.{number}", commit, "-m", f"Tivano 3.2.3 Beta {number}")
    # Noise that must never count: non-public tag shapes, task branches, other remotes.
    git(repo, "tag", "-a", "v9.9.9-alpha.1", side_commit(repo, 500, "alpha"), "-m", "alpha")
    git(repo, "tag", "-a", "droppy-2.0", side_commit(repo, 600, "droppy"), "-m", "droppy")
    git(repo, "update-ref", "refs/heads/tivano/task", side_commit(repo, 700, "task"))
    git(repo, "update-ref", "refs/remotes/upstream/main", side_commit(repo, 800, "upstream"))
    git(repo, "update-ref", "refs/remotes/thor/beta", side_commit(repo, 900, "mirror"))

    out = set_version(repo, "release", "3.3.0")
    expect(file_build(repo) == 85,
           f"stable after 3.2.3-beta.4 (84) must take build 85, got {file_build(repo)} ({out!r}); "
           "main's own file (80) is not the counter")
    expect("v3.2.3-beta.4" in out, f"set_version.py must name the build it followed, got {out!r}")
    git(repo, "commit", "-qam", "Prepare Tivano 3.3.0")
    git(repo, "tag", "-a", "v3.3.0", "-m", "Tivano 3.3.0")

    # An in-flight beta prepared but not yet published still holds its build.
    git(repo, "update-ref", "refs/heads/beta", side_commit(repo, 86, "Prepare Tivano 3.3.1-beta.1"))
    out = set_version(repo, "release", "3.3.1")
    expect(file_build(repo) == 87, f"stable after an unpublished beta at 86 must take 87, got {file_build(repo)} ({out!r})")
    git(repo, "update-ref", "refs/remotes/origin/preview", side_commit(repo, 90, "Prepare Tivano 3.4.0-preview.1"))
    out = set_version(repo, "release", "3.3.1-beta.2")
    expect(file_build(repo) == 91, f"a build after origin/preview at 90 must be 91, got {file_build(repo)} ({out!r})")
    git(repo, "checkout", "-q", "--", "config/release.xcconfig")

    out = set_version(repo, "dev", "3.3.1")
    expect(file_build(repo, "dev") == 11, f"Dev keeps its own counter (10 -> 11), got {file_build(repo, 'dev')} ({out!r})")
    out = set_version(repo, "preview", "3.0.0-preview.2")
    expect(file_build(repo, "preview") == 21,
           f"local Preview keeps its own counter (20 -> 21), got {file_build(repo, 'preview')} ({out!r})")
    git(repo, "checkout", "-q", "--", "config")
    print("PASS set_version.py release takes the build after every public tag and channel branch")


def check_without_history(base: Path, repo: Path) -> None:
    for copy in (base / "copy", repo / "nested-copy"):
        (copy / "scripts").mkdir(parents=True)
        shutil.copytree(repo / "config", copy / "config")
        for name in ("set_version.py", "build_number.py"):
            shutil.copy2(repo / "scripts" / name, copy / "scripts" / name)
        set_version(copy, "release", "3.4.0")
        expect(file_build(copy) == 86,
               f"{copy.name}: a tree without its own Git history must keep the plain +1 (85 -> 86), "
               f"got {file_build(copy)}")
        result = check(copy)
        expect(result.returncode != 0 and "No Git history" in result.stderr,
               f"{copy.name}: check must refuse without history, got rc={result.returncode} {result.stderr!r}")
    shutil.rmtree(repo / "nested-copy")
    print("PASS copied trees keep their own counter and the check refuses them")


def check_gate(base: Path, repo: Path) -> None:
    write_release(repo, 81, "3.3.0")
    result = check(repo, "--exclude-tag", "v3.3.0")
    expect(result.returncode != 0 and "84" in result.stderr and "v3.2.3-beta.4" in result.stderr,
           f"build 81 under published 84 must fail and name v3.2.3-beta.4, got rc={result.returncode} "
           f"out={result.stdout!r} err={result.stderr!r}")
    write_release(repo, 84, "3.3.0")
    result = check(repo, "--exclude-tag", "v3.3.0")
    expect(result.returncode != 0, "a build equal to a published one must fail")
    git(repo, "checkout", "-q", "--", "config/release.xcconfig")  # 85, tagged v3.3.0
    result = check(repo, "--exclude-tag", "v3.3.0")
    expect(result.returncode == 0,
           f"republishing v3.3.0 at 85 must pass; only published tags gate, not the unpublished beta "
           f"branch at 86. Got {result.stderr!r}")
    result = check(repo)
    expect(result.returncode != 0, "without --exclude-tag, v3.3.0's own build must count as taken")

    dmg = make_dmg(base, 85)
    result = check(repo, "--exclude-tag", "v3.3.0", "--dmg", str(dmg))
    expect(result.returncode == 0, f"a disk image carrying build 85 must match the checkout's 85, got {result.stderr!r}")
    write_release(repo, 86, "3.3.0")
    result = check(repo, "--exclude-tag", "v3.3.0", "--dmg", str(dmg))
    expect(result.returncode != 0 and "carries build 85" in result.stderr,
           f"a disk image carrying build 85 must not ship as 86, got rc={result.returncode} err={result.stderr!r}")
    git(repo, "checkout", "-q", "--", "config/release.xcconfig")

    # A beta tagged from another checkout exists only on origin, on a commit this repository
    # has never seen and no branch reaches, so an ordinary fetch would not bring it.
    origin = base / "origin.git"
    run(["git", "init", "-q", "--bare", str(origin)], base)
    git(repo, "remote", "add", "origin", str(origin))
    git(repo, "push", "-q", "origin", "main")
    other = base / "other"
    run(["git", "clone", "-q", "-b", "main", str(origin), str(other)], base)
    git(other, "tag", "-a", "v3.3.1-beta.1", side_commit(other, 88, "Tivano 3.3.1 Beta 1"), "-m", "beta")
    git(other, "push", "-q", "origin", "refs/tags/v3.3.1-beta.1")
    git(repo, "fetch", "-q", "origin")
    expect(run(["git", "rev-parse", "-q", "--verify", "refs/tags/v3.3.1-beta.1"], repo, ok=False).returncode != 0,
           "fixture: an ordinary fetch must not have brought origin's off-branch beta tag")
    write_release(repo, 86, "3.3.1")
    result = check(repo, "--exclude-tag", "v3.3.1")
    expect(result.returncode == 0, f"without --fetch only local tags count, got {result.stderr!r}")
    result = check(repo, "--fetch", "--exclude-tag", "v3.3.1")
    expect(result.returncode != 0 and "v3.3.1-beta.1" in result.stderr,
           f"--fetch must see origin's v3.3.1-beta.1 (88), got rc={result.returncode} err={result.stderr!r}")
    git(repo, "checkout", "-q", "--", "config/release.xcconfig")
    print("PASS build_number.py check refuses builds at or below a published tag")


def make_dmg(base: Path, build: int) -> Path:
    source = base / "dmg-source"
    contents = source / "Tivano.app/Contents"
    contents.mkdir(parents=True)
    with (contents / "Info.plist").open("wb") as stream:
        plistlib.dump({"CFBundleIdentifier": "dev.tivano.Tivano", "CFBundleVersion": str(build)}, stream)
    dmg = base / "Tivano-3.3.0.dmg"
    run(["hdiutil", "create", "-quiet", "-fs", "HFS+", "-volname", "Tivano", "-srcfolder", str(source), str(dmg)], base)
    return dmg


STUB_RELEASE = """#!/bin/bash
# Stands in for the notarized build: records what ship.sh handed it, then stops the run.
set -euo pipefail
cd "$(dirname "$0")/.."
sed -nE 's/^CURRENT_PROJECT_VERSION *= *([0-9]+).*/\\1/p' config/release.xcconfig >> "$SHIP_PROBE"
exit 3
"""

CHANGELOG = """# Changelog

## [Unreleased]
{sections}
## [3.3.0] - 2026-12-14

### English

### Bug fixes

- Something.
"""


def check_ship_reprepare(base: Path) -> None:
    repo = base / "ship"
    (repo / "scripts").mkdir(parents=True)
    (repo / "config").mkdir()
    for name in ("ship.sh", "set_version.py", "build_number.py", "release_credits.py", "release_line_checks.py"):
        shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
    (repo / "scripts/release.sh").write_text(STUB_RELEASE, encoding="utf-8")
    (repo / "scripts/release.sh").chmod(0o755)
    write_release(repo, 85, "3.3.0")
    (repo / "config/dev.xcconfig").write_text(
        "MARKETING_VERSION = 3.3.0\nTIVANO_RELEASE_VERSION = $(MARKETING_VERSION)\nCURRENT_PROJECT_VERSION = 10\n",
        encoding="utf-8")
    (repo / "CHANGELOG.md").write_text(CHANGELOG.format(sections=""), encoding="utf-8")
    run(["git", "init", "-q", "-b", "main", str(repo)], base)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "Prepare Tivano 3.3.0")
    git(repo, "tag", "-a", "v3.3.0", "-m", "Tivano 3.3.0")
    # 3.3.1 was prepared at build 86 and pushed, but not yet tagged or published...
    write_release(repo, 86, "3.3.1")
    (repo / "config/dev.xcconfig").write_text(
        "MARKETING_VERSION = 3.3.1\nTIVANO_RELEASE_VERSION = $(MARKETING_VERSION)\nCURRENT_PROJECT_VERSION = 11\n",
        encoding="utf-8")
    (repo / "CHANGELOG.md").write_text(
        CHANGELOG.format(sections="\n## [3.3.1] - 2026-12-15\n\n### English\n\n### Bug fixes\n\n- More.\n\n### Thanks\n\n- No outside contributors.\n"),
        encoding="utf-8")
    git(repo, "commit", "-qam", "Prepare Tivano 3.3.1")
    prepared = git(repo, "rev-parse", "HEAD")
    origin = base / "ship-origin.git"
    run(["git", "init", "-q", "--bare", str(origin)], base)
    git(repo, "remote", "add", "origin", str(origin))
    git(repo, "push", "-q", "origin", "main", "refs/tags/v3.3.0")
    # ...when a beta shipped from another checkout took build 87.
    other = base / "ship-other"
    run(["git", "clone", "-q", "-b", "main", str(origin), str(other)], base)
    git(other, "tag", "-a", "v3.4.0-beta.1", side_commit(other, 87, "Tivano 3.4.0 Beta 1"), "-m", "beta")
    git(other, "push", "-q", "origin", "refs/tags/v3.4.0-beta.1")

    probe = base / "ship-probe"
    env = {key: value for key, value in ENV.items() if key != "TIVANO_REQUIRE_CI_GATE"}
    env["SHIP_PROBE"] = str(probe)

    def ship() -> subprocess.CompletedProcess[str]:
        return subprocess.run(["bash", str(repo / "scripts/ship.sh"), "3.3.1"], cwd=repo, env=env,
                              capture_output=True, text=True, timeout=60)

    first = ship()
    builds = probe.read_text(encoding="utf-8").split() if probe.exists() else []
    expect(builds == ["88"],
           f"ship.sh must build 3.3.1 at 88, after v3.4.0-beta.1's 87, got {builds} "
           f"(rc={first.returncode}, out={first.stdout[-1500:]!r}, err={first.stderr[-1500:]!r})")
    head = git(repo, "rev-parse", "main")
    expect(git(repo, "log", "-1", "--format=%s", "main") == "Prepare Tivano 3.3.1"
           and git(repo, "rev-parse", "main^") == prepared,
           "ship.sh must take the new build in one more Prepare Tivano 3.3.1 commit on top of the old one")
    expect(file_build(repo) == 88, f"main's checkout must hold build 88, got {file_build(repo)}")
    second = ship()
    builds = probe.read_text(encoding="utf-8").split()
    expect(builds == ["88", "88"] and git(repo, "rev-parse", "main") == head,
           f"a rerun must accept the new Prepare as is, got builds {builds} "
           f"(rc={second.returncode}, err={second.stderr[-1500:]!r})")
    print("PASS ship.sh takes a newer build for an overtaken Prepare and a rerun accepts it")


def code_lines(path: Path) -> str:
    return "\n".join(line for line in path.read_text(encoding="utf-8").splitlines()
                     if not line.lstrip().startswith("#"))


def check_wiring() -> None:
    release = code_lines(ROOT / "scripts/release.sh")
    gate = release.find('python3 scripts/build_number.py check --fetch --exclude-tag "v$VERSION"')
    expect(gate >= 0, "scripts/release.sh must run build_number.py check --fetch for v$VERSION")
    for marker in ('if [ "$PREFLIGHT_ONLY" = 1 ]; then', "xcodebuild"):
        position = release.find(marker)
        expect(position > gate, f"scripts/release.sh must check the build number before {marker!r}")
    publish = code_lines(ROOT / "scripts/publish_release.sh")
    tagging = publish[publish.find('step "Tagging $TAG"'):]
    gate = ('if [ "$(jq \'length\' <<< "$REMOTE_TAG")" = 0 ]; then\n'
            '  python3 scripts/build_number.py check --fetch --exclude-tag "$TAG" --dmg "$DMG"\nfi\n'
            'if ! git rev-parse -q --verify "refs/tags/$TAG" > /dev/null; then\n'
            '  git tag -a "$TAG"')
    expect(publish.find('step "Tagging $TAG"') >= 0 and gate in tagging,
           "scripts/publish_release.sh must check build and DMG for every tag not yet on origin, "
           "before and independently of creating the local tag")
    for name in ("ship_beta.sh", "ship_preview.sh"):
        text = code_lines(ROOT / "scripts" / name)
        built = text.find("scripts/release.sh")
        recheck = text.find('python3 scripts/build_number.py check --fetch --exclude-tag "$TAG" '
                            '--dmg "build.noindex/Tivano-$VERSION.dmg"')
        tag = text.find('git tag -a "$TAG"')
        expect(0 <= built < recheck < tag,
               f"scripts/{name} must recheck the build number against its disk image after building and before tagging")
    ship = code_lines(ROOT / "scripts/ship.sh")
    expect('python3 scripts/set_version.py release "$VERSION"' in ship,
           "scripts/ship.sh must take the stable build through set_version.py release")
    print("PASS release.sh, ship_beta.sh, ship_preview.sh and publish_release.sh gate the build number")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="tivano-build-number-") as directory:
        base = Path(directory).resolve()
        repo = make_repo(base)
        check_allocation(repo)
        check_without_history(base, repo)
        check_gate(base, repo)
        check_ship_reprepare(base)
    check_wiring()
    return 0


if __name__ == "__main__":
    sys.exit(main())
