#!/usr/bin/env python3
"""Decide which release line a tree is on and verify that it belongs there.

From 4.0 on, the branches diverge for good. `beta` is the permanent 4.0 line (4.0.0-beta.1,
beta.2, ...) and receives everything `main` gets by ordinary merges main -> beta. The stable line
(`main`, the 3.x releases and `preview`) never contains the Workspace feature or any later
4.0-only feature, and nothing merges from beta into main unless the owner explicitly ends the split.

The 4.0-only paths are listed in config/beta-only-paths.txt, which lives on both lines unchanged.
This script always applies FALLBACK_PATHS as well, so deleting or emptying the list cannot disarm it.

    scripts/release_line_checks.py                              # working tree, --expect auto
    scripts/release_line_checks.py --ref main --expect stable   # a ref, read without a checkout
    scripts/release_line_checks.py --ref HEAD --expect beta
    scripts/release_line_checks.py --self-test                  # proves both failures and both passes

--expect auto takes the line from the branch when it is main or preview (stable) or beta, so a merge
from beta cannot reclassify main by bringing its own version along. Any other branch, commit or tag
is decided by config/release.xcconfig: beta when TIVANO_RELEASE_VERSION is X.Y.Z-beta.N with X >= 4,
stable otherwise. The stable line fails when any listed path exists or any
Swift file under Tivano/ mentions WorkspaceCenter, WorkspaceFeature or workspaceRef as an identifier.
The beta line fails when no listed path exists, when Tivano/Core/Models/Workspace.swift no longer
declares the WorkspaceFeature gate (a static isAvailable that tells the Release edition from a
-beta. version, so stable builds never show the feature), or when MARKETING_VERSION's major is
below 4. A failed check exits 1 and names every problem; nothing is built, published or checked out.
"""
from __future__ import annotations

import argparse
import fnmatch
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
LIST_PATH = "config/beta-only-paths.txt"
RELEASE_CONFIG = "config/release.xcconfig"
GATE_PATH = "Tivano/Core/Models/Workspace.swift"
SWIFT_ROOT = "Tivano/"

# The same patterns as config/beta-only-paths.txt and the fallback in .githooks/pre-push; keep the
# three in step. A directory prefix ends with "/", anything else is an exact path or a glob.
FALLBACK_PATHS = (
    "Tivano/App/Workspace/",
    "Tivano/App/Views/Workspace/",
    "Tivano/Services/Workspace/",
    "Tivano/Core/Models/Workspace.swift",
    "Tivano/Core/Models/WorkspacePrompts.swift",
    "Tivano/Core/Models/WorkspaceRules.swift",
    "Tivano/Services/Store/WorkspaceLedgerStore.swift",
    "Tivano/Services/Git/WorkspaceLanding.swift",
    "scripts/workspace_ledger_checks.py",
    "scripts/workspace_tools_checks.py",
    "scripts/workspace_landing_checks.py",
    "scripts/workspace_engine_checks.py",
)
# Identifiers only the 4.0 line may mention; extend here when a later 4.0-only feature lands.
BETA_ONLY_IDENTIFIERS = ("WorkspaceCenter", "WorkspaceFeature", "workspaceRef")
IDENTIFIER_PATTERN = "|".join(re.escape(name) for name in BETA_ONLY_IDENTIFIERS)

STABLE, BETA, AUTO = "stable", "beta", "auto"
# Local and remote-tracking branches whose name alone fixes the line, whatever version they carry.
BRANCH_LINES = {"main": STABLE, "preview": STABLE, "beta": BETA}
LINE_BRANCH = re.compile(r"refs/(?:heads|remotes/[^/]+)/(main|preview|beta)")
BETA_VERSION = re.compile(r"([0-9]+)\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*")
NUMERIC_VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")
GATE_TYPE = re.compile(r"\b(?:enum|struct|class|actor)\s+WorkspaceFeature\b")
GATE_MEMBER = re.compile(r"\bstatic\s+(?:let|var|func)\s+isAvailable\b")


class CheckError(Exception):
    """The tree could not be read at all."""


class Tree:
    """The files of one Git tree: the working tree (ref None) or a ref, read without a checkout."""

    def __init__(self, root: Path, ref: str | None):
        self.root = root
        self.ref = ref

    def where(self, path: str) -> str:
        return path if self.ref is None else f"{self.ref}:{path}"

    def git(self, *args: str) -> subprocess.CompletedProcess:
        env = dict(os.environ, LC_ALL="C")
        return subprocess.run(["git", "-C", str(self.root), *args], env=env, capture_output=True,
                              encoding="utf-8", errors="replace")

    def paths(self) -> list[str]:
        """Every file path: tracked plus untracked (not ignored) files, or the ref's blobs."""
        if self.ref is None:
            out = self.git("ls-files", "-z", "--cached", "--others", "--exclude-standard")
        else:
            out = self.git("ls-tree", "-r", "--name-only", "-z", self.ref)
        if out.returncode != 0:
            raise CheckError(f"cannot list {self.where('the tree')} under {self.root}: {out.stderr.strip()}")
        return [path for path in out.stdout.split("\0") if path]

    def read(self, path: str) -> str | None:
        """A file's text, or None when the tree does not have it."""
        if self.ref is None:
            try:
                return (self.root / path).read_text(encoding="utf-8")
            except OSError:
                return None
        out = self.git("show", f"{self.ref}:{path}")
        return out.stdout if out.returncode == 0 else None

    def identifier_hits(self) -> list[str]:
        """`path:line` for every Swift file under SWIFT_ROOT that mentions a 4.0-only identifier."""
        # -w matches whole identifiers (letters, digits and underscore bound a word), -I skips binaries;
        # the order is options, pattern, then the rev and the pathspec (git grep synopsis).
        args = ["grep", "-n", "-w", "-I", "--no-textconv"]
        if self.ref is None:
            args.append("--untracked")
        args += ["-E", IDENTIFIER_PATTERN]
        if self.ref is not None:
            args.append(self.ref)
        out = self.git(*args, "--", SWIFT_ROOT)
        if out.returncode not in (0, 1):
            raise CheckError(f"cannot search {self.where('the tree')}: {out.stderr.strip()}")
        hits = []
        for line in out.stdout.splitlines():
            parts = line.split(":", 3)
            path, number = (parts[1], parts[2]) if self.ref is not None else (parts[0], parts[1])
            if path.endswith(".swift"):
                hits.append(f"{path}:{number}")
        return hits


def parse_patterns(text: str) -> list[str]:
    patterns = []
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if line:
            patterns.append(line)
    return patterns


def list_patterns(tree: Tree) -> list[str]:
    """The tree's own list when it has one, always together with the fallback."""
    patterns = list(FALLBACK_PATHS)
    text = tree.read(LIST_PATH)
    for pattern in parse_patterns(text) if text is not None else ():
        if pattern not in patterns:
            patterns.append(pattern)
    return patterns


def matches(path: str, pattern: str) -> bool:
    if pattern.endswith("/"):
        return path.startswith(pattern)
    if any(char in pattern for char in "*?["):
        return fnmatch.fnmatchcase(path, pattern)
    return path == pattern or path.startswith(pattern + "/")


def listed_paths(tree: Tree) -> list[str]:
    patterns = list_patterns(tree)
    return sorted(path for path in tree.paths() if any(matches(path, pattern) for pattern in patterns))


def xcconfig_value(text: str, key: str) -> str | None:
    match = re.search(rf"^{re.escape(key)}[ \t]*=[ \t]*([^\s]+)", text, re.M)
    return match[1] if match else None


def decide_line(tree: Tree) -> tuple[str, str]:
    """The line the tree's config/release.xcconfig puts it on, with the reason."""
    config = tree.read(RELEASE_CONFIG)
    if config is None:
        raise CheckError(f"{tree.where(RELEASE_CONFIG)} is missing; cannot decide the release line")
    release = xcconfig_value(config, "TIVANO_RELEASE_VERSION")
    beta = BETA_VERSION.fullmatch(release) if release else None
    reason = f"{tree.where(RELEASE_CONFIG)}: TIVANO_RELEASE_VERSION = {release}"
    if beta and int(beta[1]) >= 4:
        return BETA, reason
    return STABLE, reason


def branch_line(tree: Tree) -> str | None:
    """The line fixed by the branch being checked, or None for task branches, commits and tags."""
    out = tree.git("rev-parse", "--symbolic-full-name", tree.ref or "HEAD")
    branch = LINE_BRANCH.fullmatch(out.stdout.strip()) if out.returncode == 0 else None
    return BRANCH_LINES[branch[1]] if branch else None


def strip_comments(source: str) -> str:
    source = re.sub(r"/\*.*?\*/", " ", source, flags=re.S)
    return re.sub(r"//[^\n]*", "", source)


def brace_body(source: str, start: int) -> str:
    """The text between the next opening brace at or after `start` and its matching close."""
    opening = source.find("{", start)
    if opening < 0:
        return ""
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[opening + 1:index]
    return source[opening + 1:]


def gate_problem(source: str) -> str | None:
    """Why Tivano/Core/Models/Workspace.swift no longer keeps stable builds from showing the feature."""
    code = strip_comments(source)
    declaration = GATE_TYPE.search(code)
    if not declaration:
        return "no longer declares the WorkspaceFeature type that keeps stable builds from showing the feature"
    body = brace_body(code, declaration.end())
    if not GATE_MEMBER.search(body):
        return "no longer has a static isAvailable gate"
    if ".release" not in body or "-beta." not in body:
        return "has a WorkspaceFeature gate that no longer tells the Release edition from a -beta. version"
    return None


def stable_problems(tree: Tree) -> list[str]:
    problems = []
    present = listed_paths(tree)
    if present:
        problems.append(f"the stable line carries {len(present)} 4.0-only path(s) that belong to beta only "
                        f"({LIST_PATH}); merge main into beta, never beta into main:")
        problems.extend(f"  {path}" for path in present)
    hits = tree.identifier_hits()
    if hits:
        problems.append("the stable line mentions 4.0-only identifiers "
                        f"({', '.join(BETA_ONLY_IDENTIFIERS)}) in Swift files under {SWIFT_ROOT}:")
        problems.extend(f"  {tree.where(hit)}" for hit in hits)
    return problems


def beta_problems(tree: Tree) -> list[str]:
    problems = []
    if not listed_paths(tree):
        problems.append(f"the beta line carries none of its 4.0-only paths ({LIST_PATH}); "
                        "this is not the 4.0 line")
    gate = tree.read(GATE_PATH)
    if gate is None:
        problems.append(f"{tree.where(GATE_PATH)} is missing")
    else:
        problem = gate_problem(gate)
        if problem:
            problems.append(f"{tree.where(GATE_PATH)} {problem}")
    config = tree.read(RELEASE_CONFIG)
    marketing = xcconfig_value(config, "MARKETING_VERSION") if config is not None else None
    if not marketing or not NUMERIC_VERSION.fullmatch(marketing):
        problems.append(f"{tree.where(RELEASE_CONFIG)}: MARKETING_VERSION must be numeric X.Y.Z (got: {marketing})")
    elif int(marketing.split(".")[0]) < 4:
        problems.append(f"{tree.where(RELEASE_CONFIG)}: MARKETING_VERSION = {marketing} is below 4; "
                        "the beta line is the 4.0 line")
    return problems


def run(root: Path, ref: str | None, expect: str) -> tuple[str, str, list[str]]:
    """Check the tree at `root` (working tree, or `ref` read through Git) against `expect`.

    Returns the decided line, the reason, and the problems; an empty list passes. With AUTO the
    branch fixes the line when it is main, preview or beta; otherwise the decided line is verified. With an explicit line that line's rules are applied even when
    the tree sits on the other one, so a ship script always learns exactly what is wrong.
    """
    tree = Tree(root, ref)
    if ref is not None:
        if tree.git("rev-parse", "--verify", "--quiet", f"{ref}^{{tree}}").returncode != 0:
            raise CheckError(f"cannot resolve {ref} as a commit, tag or tree in {root}")
    line, reason = decide_line(tree)
    if expect == AUTO:
        expect = branch_line(tree) or line
    problems = []
    if expect != line:
        problems.append(f"expected the {expect} line, but this tree is on the {line} line ({reason})")
    problems.extend(stable_problems(tree) if expect == STABLE else beta_problems(tree))
    return line, reason, problems


def report(line: str, wanted: str, reason: str, problems: list[str]) -> int:
    """Print the verdict; problems go to stderr so a caller's capture never loses them."""
    print(f"release line: {line} ({reason})", flush=True)
    if not problems:
        print(f"OK: {wanted} line verified")
        return 0
    print(f"FAIL: this tree does not satisfy the {wanted} line check:", file=sys.stderr)
    for problem in problems:
        print(f"  - {problem}", file=sys.stderr)
    print("Nothing was built or published. The stable line (main, 3.x releases, preview) never contains "
          "the 4.0-only Workspace feature; see docs/packaging.md.", file=sys.stderr)
    return 1


def self_test() -> int:
    """Build small temporary repositories and prove both failures and both passes."""
    failures: list[str] = []
    env = dict(os.environ,
               GIT_AUTHOR_NAME="release-line self-test", GIT_AUTHOR_EMAIL="self-test@example.invalid",
               GIT_COMMITTER_NAME="release-line self-test", GIT_COMMITTER_EMAIL="self-test@example.invalid",
               GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", LC_ALL="C")

    def git(repo: Path, *args: str) -> None:
        subprocess.run(["git", "-C", str(repo), "-c", "commit.gpgsign=false", *args],
                       env=env, check=True, capture_output=True)

    def write(repo: Path, path: str, text: str) -> None:
        target = repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def commit(repo: Path, message: str = "commit") -> None:
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", message)

    def outcomes(repo: Path, ref: str | None, expect: str) -> tuple[bool, list[str], str]:
        try:
            line, _, problems = run(repo, ref, expect)
        except CheckError as error:
            return False, [str(error)], "?"
        return not problems, problems, line

    def expect(label: str, condition: bool, problems: list[str]) -> None:
        if condition:
            print(f"  ok    {label}")
        else:
            failures.append(label)
            print(f"  FAIL  {label}")
            for problem in problems:
                print(f"          {problem}")

    def passes(label: str, repo: Path, ref: str | None, expect_line: str) -> None:
        ok, problems, _ = outcomes(repo, ref, expect_line)
        expect(label, ok, problems)

    def fails(label: str, repo: Path, ref: str | None, expect_line: str, *needles: str) -> None:
        ok, problems, _ = outcomes(repo, ref, expect_line)
        missing = [needle for needle in needles if needle not in "\n".join(problems)]
        expect(label, not ok and not missing,
               ["the check passed; it should have failed"] * ok + [f"missing from report: {needle}" for needle in missing])

    real_list = (ROOT / LIST_PATH).read_text(encoding="utf-8") if (ROOT / LIST_PATH).is_file() else ""
    stable_config = "// Stable edition.\nMARKETING_VERSION = 3.5.9\nTIVANO_RELEASE_VERSION = $(MARKETING_VERSION)\nCURRENT_PROJECT_VERSION = 99\n"
    beta_config = "// Beta line.\nMARKETING_VERSION = 4.0.0\nTIVANO_RELEASE_VERSION = 4.0.0-beta.1\nCURRENT_PROJECT_VERSION = 100\n"
    gate_swift = ('import Foundation\n\n/// Workspaces belong to the 4.0 beta line only.\n'
                  'enum WorkspaceFeature {\n'
                  '    static let isAvailable = isAvailable(edition: AppInfo.edition, version: AppInfo.releaseVersion(in: .main) ?? "")\n\n'
                  '    static func isAvailable(edition: AppEdition, version: String) -> Bool {\n'
                  '        edition != .release || version.contains("-beta.")\n'
                  '    }\n}\n')
    app_swift = "import Foundation\n\nenum AppEdition { case release, dev, preview }\n"

    def repository(name: str, config: str = stable_config, with_list: bool = True) -> Path:
        repo = base / name
        repo.mkdir()
        git(repo, "-c", "init.defaultBranch=main", "init", "-q")
        write(repo, RELEASE_CONFIG, config)
        write(repo, "Tivano/Core/Support/Text.swift", app_swift)
        write(repo, "scripts/workspace_mode_checks.py", "# stable-line check\n")
        if with_list:
            write(repo, LIST_PATH, real_list)
        commit(repo, "stable base")
        return repo

    def add_feature(repo: Path) -> None:
        write(repo, GATE_PATH, gate_swift)
        write(repo, "Tivano/App/Workspace/WorkspaceCenter.swift", "final class WorkspaceCenter {}\n")
        write(repo, "scripts/workspace_tools_checks.py", "# 4.0 check\n")

    with tempfile.TemporaryDirectory(prefix="tivano-release-line-") as directory:
        base = Path(directory)

        print("stable line")
        clean = repository("clean")
        passes("clean 3.x tree passes --expect stable (working tree)", clean, None, STABLE)
        passes("clean 3.x tree passes --expect stable (--ref HEAD)", clean, "HEAD", STABLE)
        passes("clean 3.x tree passes --expect auto and is decided stable", clean, None, AUTO)
        boundary = repository("boundary")
        write(boundary, "Tivano/App/Foo.swift",
              'enum WorkspaceCenterX {}\nlet a = myWorkspaceFeature\nlet b = workspaceRefCount\nlet d = WorkspaceFeatureSet()\n')
        commit(boundary, "near-misses")
        passes("identifier prefixes and suffixes are not identifiers (negative control)", boundary, None, STABLE)
        ok, problems, line = outcomes(boundary, None, AUTO)
        expect("auto on a 3.x tree decides stable", ok and line == STABLE, problems)

        leaked = repository("leaked")
        write(leaked, "Tivano/App/Workspace/WorkspaceCenter.swift", "final class WorkspaceCenter {}\n")
        write(leaked, "scripts/workspace_landing_checks.py", "# 4.0 check\n")
        commit(leaked, "leak paths")
        fails("stable tree with a listed directory and script fails", leaked, None, STABLE,
              "Tivano/App/Workspace/WorkspaceCenter.swift", "scripts/workspace_landing_checks.py")
        fails("the same tree fails through --ref HEAD without a checkout", leaked, "HEAD", STABLE,
              "Tivano/App/Workspace/WorkspaceCenter.swift")

        mentioned = repository("mentioned")
        write(mentioned, "Tivano/Core/Models/Library.swift", "struct Chat { var workspaceRef: WorkspaceRef? }\n")
        write(mentioned, "Tivano/App/AppModel.swift", "lazy var workspaces = WorkspaceCenter(app: self)\n")
        write(mentioned, "Tivano/UI/Chrome/Badge.swift", "let shown = WorkspaceFeature.isAvailable\n")
        write(mentioned, "Tivano/App/Views/RootView.swift", "// TODO: wire WorkspaceCenter here\n")
        commit(mentioned, "leak identifiers")
        fails("stable tree mentioning the identifiers fails and names file:line", mentioned, None, STABLE,
              "Tivano/Core/Models/Library.swift:1", "Tivano/App/AppModel.swift:1", "Tivano/UI/Chrome/Badge.swift:1",
              "Tivano/App/Views/RootView.swift:1")
        fails("stable tree fails with --expect beta too (wrong line, no paths, no gate, major below 4)", mentioned, None, BETA,
              "expected the beta line", "carries none", "Workspace.swift", "below 4")

        unlisted = repository("no-list", with_list=False)
        write(unlisted, "Tivano/Services/Workspace/WorkspaceToolServer.swift", "enum WorkspaceToolServer {}\n")
        commit(unlisted, "leak without list")
        fails("deleting the list cannot disarm the guard (fallback)", unlisted, "HEAD", STABLE,
              "Tivano/Services/Workspace/WorkspaceToolServer.swift")
        emptied = repository("empty-list")
        write(emptied, LIST_PATH, "# nothing here\n\n")
        write(emptied, "Tivano/Core/Models/WorkspacePrompts.swift", "enum WorkspacePrompts {}\n")
        commit(emptied, "leak with empty list")
        fails("emptying the list cannot disarm the guard (fallback)", emptied, "HEAD", STABLE,
              "Tivano/Core/Models/WorkspacePrompts.swift")
        extended = repository("extended-list")
        write(extended, LIST_PATH, real_list + "Tivano/Core/Models/Hyperdrive.swift\n# Tivano/Core/Models/Ignored.swift\n")
        write(extended, "Tivano/Core/Models/Hyperdrive.swift", "enum Hyperdrive {}\n")
        write(extended, "Tivano/Core/Models/Ignored.swift", "enum Ignored {}\n")
        commit(extended, "extend list")
        fails("a path added to the tree's own list is enforced", extended, "HEAD", STABLE, "Tivano/Core/Models/Hyperdrive.swift")
        ok, problems, _ = outcomes(extended, "HEAD", STABLE)
        expect("a commented-out list line is not enforced", ok is False and "Ignored.swift" not in "\n".join(problems), problems)

        old_beta = repository("old-beta", config=stable_config.replace("3.5.9", "3.2.3").replace("$(MARKETING_VERSION)", "3.2.3-beta.4"))
        passes("a pre-split 3.2.3-beta.4 tree without the feature is stable", old_beta, None, AUTO)
        preview = repository("preview", config=stable_config.replace("3.5.9", "3.6.0").replace("$(MARKETING_VERSION)", "3.6.0-preview.3"))
        add_feature(preview)
        commit(preview, "leak into preview")
        fails("a 3.6.0-preview.3 tree with the feature is stable and fails", preview, None, AUTO,
              "Tivano/App/Workspace/WorkspaceCenter.swift")
        future = repository("future-stable", config=stable_config.replace("3.5.9", "4.0.0"))
        add_feature(future)
        commit(future, "4.0 stable without decision")
        fails("a numeric 4.0.0 tree is stable until the owner ends the split", future, None, AUTO,
              "Tivano/Core/Models/Workspace.swift")

        print("beta line")
        good = repository("good-beta", config=beta_config)
        add_feature(good)
        commit(good, "4.0 feature")
        passes("4.0.0-beta.1 tree with the feature passes --expect beta", good, None, BETA)
        passes("4.0.0-beta.1 tree passes --expect beta through --ref HEAD", good, "HEAD", BETA)
        fails("auto on main refuses a 4.0.0-beta.1 tree", good, None, AUTO, "expected the stable line",
              "Tivano/App/Workspace/WorkspaceCenter.swift")
        git(good, "checkout", "-qb", "feature/four")
        ok, problems, line = outcomes(good, None, AUTO)
        expect("auto on a task branch with a 4.0.0-beta.1 tree decides beta", ok and line == BETA, problems)
        fails("the same tree fails --expect stable with every path listed", good, None, STABLE,
              "expected the stable line", "Tivano/Core/Models/Workspace.swift", "Tivano/App/Workspace/WorkspaceCenter.swift")

        no_gate = repository("no-gate", config=beta_config)
        add_feature(no_gate)
        write(no_gate, GATE_PATH, gate_swift.replace("enum WorkspaceFeature {", "enum WorkspaceSwitch {"))
        commit(no_gate, "rename gate")
        fails("beta tree whose Workspace.swift lost the WorkspaceFeature type fails", no_gate, "HEAD", BETA,
              "WorkspaceFeature type")
        no_member = repository("no-member", config=beta_config)
        add_feature(no_member)
        write(no_member, GATE_PATH, gate_swift.replace("isAvailable", "visible"))
        commit(no_member, "rename member")
        fails("beta tree without a static isAvailable gate fails", no_member, "HEAD", BETA, "static isAvailable gate")
        open_gate = repository("open-gate", config=beta_config)
        add_feature(open_gate)
        write(open_gate, GATE_PATH, "enum WorkspaceFeature {\n    static let isAvailable = true\n}\n")
        commit(open_gate, "always on")
        fails("beta tree whose gate ignores edition and -beta. version fails", open_gate, "HEAD", BETA,
              "no longer tells the Release edition")
        commented = repository("commented-gate", config=beta_config)
        add_feature(commented)
        write(commented, GATE_PATH, "enum WorkspaceFeature {\n    // .release and \"-beta.\" only in a comment\n    static let isAvailable = edition == .dev\n}\n")
        commit(commented, "comment only")
        fails("gate markers inside comments do not count", commented, "HEAD", BETA, "no longer tells the Release edition")
        no_paths = repository("no-paths", config=beta_config)
        fails("beta tree without any listed feature path fails", no_paths, "HEAD", BETA, "carries none", "Workspace.swift is missing")
        low_major = repository("low-major", config=beta_config.replace("4.0.0\n", "3.9.0\n", 1))
        add_feature(low_major)
        commit(low_major, "3.9 marketing")
        fails("beta tree with MARKETING_VERSION below 4 fails", low_major, "HEAD", BETA, "MARKETING_VERSION = 3.9.0 is below 4")

        print("merge from the beta line into a stable tree")
        merged = repository("merged")
        git(merged, "checkout", "-qb", "beta")
        write(merged, RELEASE_CONFIG, beta_config)
        add_feature(merged)
        write(merged, "CHANGELOG.md", "# Changelog\n\n## [4.0.0-beta.1] - 2026-12-25\n\n### English\n\n### Bug fixes\n\n- Workspace.\n")
        commit(merged, "4.0 beta line")
        git(merged, "checkout", "-q", "main")
        passes("main before the merge passes --expect stable", merged, "main", STABLE)
        git(merged, "merge", "--no-ff", "-qm", "Merge beta into main", "beta")
        parents = subprocess.run(["git", "-C", str(merged), "show", "-s", "--format=%P", "HEAD"],
                                 env=env, check=True, capture_output=True, text=True).stdout.split()
        expect("the merge commit really has two parents", len(parents) == 2, [str(parents)])
        fails("a merge commit from beta into main fails --ref main --expect stable (paths and identifiers)", merged, "main", STABLE,
              "Tivano/App/Workspace/WorkspaceCenter.swift", "Tivano/Core/Models/Workspace.swift")
        fails("the merged working tree fails --expect stable too", merged, None, STABLE, "scripts/workspace_tools_checks.py")
        for ref in (None, "HEAD", "main"):
            fails(f"auto keeps main stable after the merge brought 4.0.0-beta.1 along (ref {ref})", merged, ref, AUTO,
                  "expected the stable line", "Tivano/App/Workspace/WorkspaceCenter.swift")
        passes("auto on the beta branch passes as beta", merged, "beta", AUTO)
        git(merged, "branch", "preview", "main")
        fails("auto keeps preview stable too", merged, "preview", AUTO, "expected the stable line")
        passes("the beta branch itself still passes --expect beta", merged, "beta", BETA)
        head_before = subprocess.run(["git", "-C", str(merged), "rev-parse", "HEAD"], env=env, check=True, capture_output=True, text=True).stdout
        outcomes(merged, "beta", BETA)
        outcomes(merged, "main", STABLE)
        head_after = subprocess.run(["git", "-C", str(merged), "rev-parse", "HEAD"], env=env, check=True, capture_output=True, text=True).stdout
        status = subprocess.run(["git", "-C", str(merged), "status", "--porcelain"], env=env, check=True, capture_output=True, text=True).stdout
        expect("--ref never checks anything out (HEAD and working tree unchanged)", head_before == head_after and status == "", [status])
        fails("a bad ref is reported, not silently passed", merged, "refs/heads/nope", STABLE, "cannot resolve refs/heads/nope")

        print("command line")
        cli = subprocess.run([sys.executable, "-B", str(Path(__file__).resolve()), "--root", str(clean), "--expect", "stable"],
                             capture_output=True, text=True)
        expect("exit 0 and one OK line for a passing tree", cli.returncode == 0 and "OK: stable line verified" in cli.stdout, [cli.stderr])
        cli = subprocess.run([sys.executable, "-B", str(Path(__file__).resolve()), "--root", str(leaked), "--ref", "HEAD", "--expect", "stable"],
                             capture_output=True, text=True)
        expect("exit 1 and a listed path on stderr for a leaking tree",
               cli.returncode == 1 and "Tivano/App/Workspace/WorkspaceCenter.swift" in cli.stderr and "OK:" not in cli.stdout,
               [cli.stdout + cli.stderr])

    print(f"release_line_checks self-test: {'FAILED ' + str(len(failures)) if failures else 'all cases passed'}")
    return 1 if failures else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ref", help="commit, tag or branch read with git ls-tree / git show; default: the working tree")
    parser.add_argument("--expect", choices=(STABLE, BETA, AUTO), default=AUTO,
                        help="auto: main and preview are stable, beta is beta; elsewhere beta when config/release.xcconfig is X.Y.Z-beta.N with X >= 4, stable otherwise (default)")
    parser.add_argument("--self-test", action="store_true", help="prove both failures and both passes on temporary repositories")
    parser.add_argument("--root", help=argparse.SUPPRESS)  # used by --self-test only
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    root = Path(args.root).resolve() if args.root else ROOT
    try:
        line, reason, problems = run(root, args.ref, args.expect)
    except CheckError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    wanted = branch_line(Tree(root, args.ref)) or line if args.expect == AUTO else args.expect
    return report(line, wanted, reason, problems)


if __name__ == "__main__":
    sys.exit(main())
