#!/usr/bin/env python3
"""Set an edition's version (including release X.Y.Z-preview.N / X.Y.Z-beta.N), bump a patch/preview version, or let Release catch up to Dev."""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# ship.sh prepares in a fresh worktree it must find clean and empty of ignored files afterwards.
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from build_number import highest  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
parser = argparse.ArgumentParser()
parser.add_argument("edition", choices=["dev", "release", "preview"])
parser.add_argument(
    "version",
    help="X.Y.Z, X.Y.Z-preview.N (preview/release), X.Y.Z-beta.N (release), 'patch'/'next' for dev/release, 'next' for preview, or 'catch-up-dev' for release",
)
args = parser.parse_args()
path = ROOT / "config" / f"{args.edition}.xcconfig"
version = args.version
if version == "catch-up-dev":
    if args.edition != "release":
        parser.error("Only Release may catch up to Dev")
    version = re.search(r"^MARKETING_VERSION\s*=\s*(\d+\.\d+\.\d+)\s*$", (ROOT / "config/dev.xcconfig").read_text(), re.M)[1]
text = path.read_text()
if version == "patch" and args.edition not in {"dev", "release"}:
    parser.error("Only Dev and Release support 'patch'")
if version in {"patch", "next"} and args.edition in {"dev", "release"}:
    current_numeric = re.search(r"^MARKETING_VERSION\s*=\s*([0-9]+)\.([0-9]+)\.([0-9]+)\s*$", text, re.M)
    if not current_numeric:
        parser.error(f"{args.edition} config must contain numeric MARKETING_VERSION = X.Y.Z")
    version = f"{current_numeric[1]}.{current_numeric[2]}.{int(current_numeric[3]) + 1}"
elif version == "next":
    current = re.search(r"^TIVANO_RELEASE_VERSION\s*=\s*([0-9]+\.[0-9]+\.[0-9]+)-preview\.([1-9][0-9]*)\s*$", text, re.M)
    current_numeric = re.search(r"^MARKETING_VERSION\s*=\s*([0-9]+\.[0-9]+\.[0-9]+)\s*$", text, re.M)
    if not current or not current_numeric or current[1] != current_numeric[1]:
        parser.error("Preview config must contain matching numeric and full preview versions")
    version = f"{current[1]}-preview.{int(current[2]) + 1}"
prerelease = re.fullmatch(r"([0-9]+\.[0-9]+\.[0-9]+)-(preview|beta)\.[1-9][0-9]*", version)
if args.edition == "preview" and not (prerelease and prerelease[2] == "preview"):
    parser.error("Preview version must be X.Y.Z-preview.N with a positive integer N, or 'next'")
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) and not (
    (args.edition == "release" and prerelease)
    or (args.edition == "preview" and prerelease and prerelease[2] == "preview")
):
    parser.error("Version must be numeric x.y.z; the app adds Dev's prefix")
numeric = prerelease[1] if prerelease else version
full = version if prerelease else "$(MARKETING_VERSION)"
build = int(re.search(r"^CURRENT_PROJECT_VERSION\s*=\s*(\d+)\s*$", text, re.M)[1])
raised = ""
# Stable, Beta and Preview all ship as the Release app, so its build follows the highest one
# in any public tag or channel branch, not just this file (see scripts/build_number.py).
if args.edition == "release":
    top = highest(ROOT)
    if top and top[0] > build:
        build, raised = top[0], f", after build {top[0]} in {top[1]}"
build += 1
text = re.sub(r"^MARKETING_VERSION\s*=.*$", f"MARKETING_VERSION = {numeric}", text, flags=re.M)
text = re.sub(r"^CURRENT_PROJECT_VERSION\s*=.*$", f"CURRENT_PROJECT_VERSION = {build}", text, flags=re.M)
if re.search(r"^TIVANO_RELEASE_VERSION\s*=", text, re.M):
    text = re.sub(r"^TIVANO_RELEASE_VERSION\s*=.*$", f"TIVANO_RELEASE_VERSION = {full}", text, flags=re.M)
else:
    text = re.sub(r"^(MARKETING_VERSION[^\n]*)$", rf"\1\nTIVANO_RELEASE_VERSION = {full}", text, flags=re.M)
path.write_text(text)
print(f"{args.edition}: {'dev-' if args.edition == 'dev' else ''}{version} (build {build}{raised})")
