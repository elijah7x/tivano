#!/usr/bin/env python3
"""Stream replies through the production MarkdownView, offscreen.

Compiles Tivano/Core and Tivano/UI as they are with a small harness that grows replies
block by block and lays out every step, with and without merged prose runs. The first
cases are the 3.5.0 crash (two paragraphs, then any other block); forty seeded mixes
follow, then provider token counts too large to add. A trap kills the harness and fails
the check. The window is never shown, takes no focus, and HOME is temporary.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / 'scripts/fixtures/markdown_stream_render/main.swift'
# The app's Swift 6 mode with SWIFT_APPROACHABLE_CONCURRENCY (see project.yml).
FEATURES = ('NonisolatedNonsendingByDefault', 'InferIsolatedConformances', 'InferSendableFromCaptures',
            'GlobalActorIsolatedTypesUsability', 'DisableOutwardActorInference')


def main():
    sources = sorted(str(path) for layer in ('Core', 'UI') for path in (ROOT / 'Tivano' / layer).rglob('*.swift'))
    if not any(path.endswith('/MarkdownView.swift') for path in sources):
        sys.exit('FAIL: MarkdownView.swift not found')
    with tempfile.TemporaryDirectory(prefix='tivano-markdown-stream-') as folder:
        binary = Path(folder) / 'StreamRender'
        command = ['xcrun', 'swiftc', '-swift-version', '6', '-target', 'arm64-apple-macos15.0', '-Onone',
                   '-j', str(min(6, os.cpu_count() or 1)), '-module-name', 'StreamRender', '-suppress-warnings',
                   '-module-cache-path', str(Path(folder) / 'modules'), '-o', str(binary)]
        for feature in FEATURES:
            command += ['-enable-upcoming-feature', feature]
        build = subprocess.run([*command, str(HARNESS), *sources], text=True, capture_output=True)
        if build.returncode:
            errors = [line for line in build.stderr.splitlines() if 'error:' in line]
            sys.exit('FAIL: harness did not compile\n' + '\n'.join(errors[:20] or [build.stderr[-4000:]]))
        run = subprocess.run([str(binary)], text=True, capture_output=True, timeout=120,
                             env={**os.environ, 'HOME': folder, 'CFFIXED_USER_HOME': folder})
        lines = run.stdout.splitlines()
        if run.returncode or not lines or lines[-1] != 'PASS markdown stream render':
            last = lines[-1] if lines else 'no output'
            sys.exit(f'FAIL: exit {run.returncode} at "{last}"\n{run.stderr[-3000:]}')
        print(f'PASS markdown stream render ({len(lines) - 2} replies)')


if __name__ == '__main__':
    main()
