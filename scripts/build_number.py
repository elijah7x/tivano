#!/usr/bin/env python3
"""Keeps the Release app's build number (CFBundleVersion) one strictly increasing counter.

Stable (vX.Y.Z), Beta (vX.Y.Z-beta.N) and Preview (vX.Y.Z-preview.N) releases all ship as
dev.tivano.Tivano with CURRENT_PROJECT_VERSION from config/release.xcconfig, but prereleases
are prepared on their own branches and tagged on commits outside main. main's file alone
therefore lags the highest build already in use (3.3.0 shipped as build 81 after 3.2.3-beta.4
had shipped as 84). `scripts/set_version.py release` takes the next build after every public
tag and channel branch. `scripts/release.sh` (before archiving), `scripts/ship_beta.sh` and
`scripts/ship_preview.sh` (before tagging) and `scripts/publish_release.sh` (for any tag not yet
public) refuse a build that is not above every published one or, given a disk image, is not the
build it carries; `scripts/ship.sh` takes a new build for a Prepare a newer release overtook.
Local Dev and Preview editions keep their own counters.

  scripts/build_number.py highest
      prints the highest Release build in public tags and main/beta/preview branches
  scripts/build_number.py check [--fetch] [--exclude-tag vX.Y.Z] [--dmg Tivano-X.Y.Z.dmg]
      fails unless this checkout's Release build is above every published tag's (and, with
      --dmg, is the build that disk image carries)
"""
from __future__ import annotations

import argparse
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONFIG = "config/release.xcconfig"
PUBLIC_TAG = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-(?:beta|preview)\.[1-9][0-9]*)?")
CHANNEL_BRANCHES = frozenset({"main", "beta", "preview"})
BUILD = re.compile(r"^CURRENT_PROJECT_VERSION\s*=\s*(\d+)\s*$", re.M)


def build_in(text: str) -> int | None:
    match = BUILD.search(text)
    return int(match[1]) if match else None


def has_history(root: Path) -> bool:
    """Only a checkout's own Git history counts; a copied tree has none to consult, and one
    nested inside another repository must not borrow that repository's tags."""
    return (root / ".git").exists()


def git(root: Path, *args: str, stdin: bytes | None = None) -> bytes:
    result = subprocess.run(["git", "-C", str(root), *args], input=stdin, capture_output=True)
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", "replace").strip()
        sys.exit(f"git {' '.join(args)} failed in {root}: {detail}")
    return result.stdout


def public_tags(root: Path) -> list[str]:
    names = git(root, "for-each-ref", "--format=%(refname)", "refs/tags/").decode().split()
    return [name for name in names if PUBLIC_TAG.fullmatch(name.removeprefix("refs/tags/"))]


def channel_branches(root: Path) -> list[str]:
    """Local and origin main/beta/preview. Other remotes are build-host mirrors of this
    repository or upstream Droppy Code, a different app whose builds must not count."""
    refs = [f"refs/heads/{name}" for name in sorted(CHANNEL_BRANCHES)]
    refs += [f"refs/remotes/origin/{name}" for name in sorted(CHANNEL_BRANCHES)]
    present = git(root, "for-each-ref", "--format=%(refname)", *refs).decode().split()
    return [ref for ref in refs if ref in present]


def builds(root: Path, refs: list[str]) -> list[tuple[int, str]]:
    """Reads config/release.xcconfig at every ref in one `git cat-file --batch` call."""
    if not refs:
        return []
    data = git(root, "cat-file", "--batch", stdin="".join(f"{ref}:{CONFIG}\n" for ref in refs).encode())
    found, position = [], 0
    for ref in refs:
        end = data.index(b"\n", position)
        header = data[position:end].split()
        position = end + 1
        if len(header) != 3:  # "<name> missing": this ref predates config/release.xcconfig
            continue
        size = int(header[2])
        build = build_in(data[position:position + size].decode("utf-8", "replace"))
        position += size + 1
        if build is not None:
            found.append((build, ref))
    return found


def short_name(ref: str) -> str:
    for prefix in ("refs/tags/", "refs/heads/", "refs/remotes/"):
        if ref.startswith(prefix):
            return ref[len(prefix):]
    return ref


def highest(root: Path = ROOT, *, branches: bool = True, exclude_tag: str | None = None) -> tuple[int, str] | None:
    """The highest Release build in public tags (and, unless branches is False, the local and
    remote main/beta/preview branches), with the ref that carries it; None without history."""
    if not has_history(root):
        return None
    refs = [ref for ref in public_tags(root) if ref != f"refs/tags/{exclude_tag}"]
    if branches:
        refs += channel_branches(root)
    found = builds(root, refs)
    if not found:
        return None
    build, ref = max(found)
    return build, short_name(ref)


def dmg_build(dmg: Path) -> int:
    """CFBundleVersion of the app inside a disk image, mounted read-only and detached again."""
    with tempfile.TemporaryDirectory(prefix="tivano-dmg-") as mount:
        attached = subprocess.run(
            ["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-noverify",
             "-mountpoint", mount, str(dmg)], capture_output=True, text=True)
        if attached.returncode != 0:
            sys.exit(f"Could not mount {dmg}: {attached.stderr.strip()}")
        try:
            apps = sorted(Path(mount).glob("*.app/Contents/Info.plist"))
            if len(apps) != 1:
                sys.exit(f"{dmg} must hold exactly one app; found {len(apps)}.")
            with apps[0].open("rb") as stream:
                version = str(plistlib.load(stream).get("CFBundleVersion", ""))
        finally:
            subprocess.run(["hdiutil", "detach", mount, "-force", "-quiet"], capture_output=True)
    if not version.isdigit():
        sys.exit(f"{dmg} has no numeric CFBundleVersion (got {version!r}).")
    return int(version)


def check(root: Path, fetch: bool, exclude_tag: str | None, dmg: Path | None = None) -> None:
    if not has_history(root):
        sys.exit(f"No Git history at {root}; cannot check the Release build number.")
    if fetch:
        # Prerelease tags sit on commits outside every branch, so an ordinary fetch misses them.
        git(root, "fetch", "--quiet", "origin", "refs/tags/*:refs/tags/*")
    current = build_in((root / CONFIG).read_text(encoding="utf-8"))
    if current is None:
        sys.exit(f"{CONFIG} has no numeric CURRENT_PROJECT_VERSION.")
    if dmg is not None:
        shipped = dmg_build(dmg)
        if shipped != current:
            sys.exit(
                f"{dmg.name} carries build {shipped}, but {CONFIG} says {current}: it was built from "
                "another revision. Rebuild it with scripts/release.sh before publishing."
            )
    top = highest(root, branches=False, exclude_tag=exclude_tag)
    if top and current <= top[0]:
        sys.exit(
            f"Release build {current} is not above build {top[0]}, already published as {top[1]}. "
            "For a stable release, rerun scripts/ship.sh <version>: it commits a new Prepare with the "
            "next build (remove any build worktree it reports as retained first). On a beta or preview "
            "branch, rerun python3 scripts/set_version.py release <version>, commit it, and ship again."
        )
    above = f"; highest published is {top[0]} ({top[1]})" if top else ""
    shipped_note = " and matches the disk image" if dmg is not None else ""
    print(f"Release build {current} is above every published build{above}{shipped_note}.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("highest", help="print the highest Release build in tags and channel branches")
    checker = commands.add_parser("check", help="fail unless this checkout's build is above every published tag")
    checker.add_argument("--fetch", action="store_true", help="fetch origin's tags first")
    checker.add_argument("--exclude-tag", help="ignore this tag (the version being built or republished)")
    checker.add_argument("--dmg", type=Path, help="also require this disk image's app to carry the same build")
    args = parser.parse_args()
    if args.command == "highest":
        top = highest(ROOT)
        print(f"{top[0]} {top[1]}" if top else "0")
    else:
        check(ROOT, args.fetch, args.exclude_tag, args.dmg)


if __name__ == "__main__":
    main()
