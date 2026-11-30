#!/usr/bin/env python3
"""Every check script runs on the build host's Python 3.9.

The build host runs `scripts/verify.py --all` with the system `/usr/bin/python3` (3.9),
while owner hosts usually run a newer Python, so a 3.10+ construct passes locally and only
fails on the build host, where the check dies at import before testing anything. Two such
scripts reached dev this way (`int | None` in a signature, evaluated when the `def` runs).

Rules, for every `scripts/*.py`:
1. The file parses with the 3.9 grammar (`ast.parse(..., feature_version=(3, 9))`), which
   rejects `match`, `except*`, `type` aliases and other newer syntax.
2. Without `from __future__ import annotations`, no annotation that 3.9 evaluates at
   definition time (function arguments and returns, module and class level variables) may
   use the `X | Y` union operator.
"""
from __future__ import annotations

import ast
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"


def has_future_annotations(tree: ast.Module) -> bool:
    for node in tree.body:
        if isinstance(node, ast.ImportFrom) and node.module == "__future__":
            if any(alias.name == "annotations" for alias in node.names):
                return True
    return False


def uses_union(annotation: ast.AST | None) -> bool:
    if annotation is None:
        return False
    return any(isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr) for node in ast.walk(annotation))


def evaluated_annotations(tree: ast.Module):
    """Annotations 3.9 evaluates eagerly: signatures anywhere, variables outside functions."""
    def visit(node: ast.AST, in_function: bool):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            arguments = node.args
            for argument in (*arguments.posonlyargs, *arguments.args, *arguments.kwonlyargs,
                             arguments.vararg, arguments.kwarg):
                if argument is not None:
                    yield argument.annotation, argument.lineno
            yield node.returns, node.lineno
            for child in node.body:
                yield from visit(child, True)
            return
        if isinstance(node, ast.AnnAssign) and not in_function:
            yield node.annotation, node.lineno
        for child in ast.iter_child_nodes(node):
            yield from visit(child, in_function)

    yield from visit(tree, False)


def main() -> int:
    paths = sorted({
        *SCRIPTS.glob("*.py"),
        *(SCRIPTS / "blackbox_replay").rglob("*.py"),
        *(SCRIPTS / "fixtures").rglob("*.py"),
    })
    if not paths:
        print(f"FAIL no scripts found under {SCRIPTS}")
        return 1
    failures = []
    for path in paths:
        relative = path.relative_to(ROOT)
        source = path.read_text()
        try:
            tree = ast.parse(source, filename=str(relative), feature_version=(3, 9))
        except SyntaxError as error:
            failures.append(f"{relative}:{error.lineno}: not valid Python 3.9 syntax ({error.msg})")
            continue
        if has_future_annotations(tree):
            continue
        for annotation, line in evaluated_annotations(tree):
            if uses_union(annotation):
                failures.append(f"{relative}:{line}: 'X | Y' annotation is evaluated on Python 3.9; "
                                "add 'from __future__ import annotations' or use Optional/Union")
    for failure in failures:
        print("FAIL " + failure)
    if failures:
        print(f"{len(failures)} Python 3.9 compatibility problems.")
        return 1
    print(f"PASS {len(paths)} scripts parse as Python 3.9 and evaluate no 'X | Y' annotations")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
