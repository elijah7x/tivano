#!/usr/bin/env python3
"""Offline four-layer architecture typecheck and negative-control verification.

Verifies with `swiftc -typecheck` that Tivano's one-way layer boundaries hold:
- Core compiles standalone (no Services, UI, or App dependency)
- Core + Services compiles standalone (no UI or App dependency)
- Core + UI compiles standalone (no Services or App dependency)

Each group is paired with must-fail probes referencing forbidden-layer types so
the typecheck gate itself is proven to catch cross-layer leaks.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

if sys.flags.optimize:
    raise SystemExit('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')

ROOT = Path(__file__).resolve().parents[1]


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def resolve_toolchain() -> tuple[str, str, str]:
    try:
        swiftc = subprocess.check_output(
            ['xcrun', '--find', 'swiftc'],
            text=True,
            timeout=30,
        ).strip()
        sdk = subprocess.check_output(
            ['xcrun', '--sdk', 'macosx', '--show-sdk-path'],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not resolve swiftc / macOS SDK via xcrun: {error}')
        raise AssertionError('unreachable')

    arch = platform.machine().strip()
    assert swiftc, 'xcrun --find swiftc returned empty path'
    assert sdk, 'xcrun --sdk macosx --show-sdk-path returned empty path'
    assert arch, 'platform.machine() returned empty architecture'
    return swiftc, sdk, arch


def collect_swift_files(directory: Path) -> list[str]:
    assert directory.is_dir(), f'expected layer directory to exist: {directory}'
    return [str(path) for path in sorted(directory.rglob('*.swift')) if path.is_file()]


def run_typecheck(
    swiftc: str,
    sdk: str,
    arch: str,
    module_name: str,
    module_cache: Path,
    files: list[str],
) -> subprocess.CompletedProcess[str]:
    cmd = [
        swiftc,
        '-typecheck',
        '-parse-as-library',
        '-swift-version', '6',
        '-enable-upcoming-feature', 'InferIsolatedConformances',
        '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
        '-D', 'DEBUG',
        '-sdk', sdk,
        '-target', f'{arch}-apple-macosx15.0',
        '-module-name', module_name,
        '-module-cache-path', str(module_cache),
        '-enable-batch-mode',
        '-j', '4',
        *files,
    ]
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)


def check_positive(
    label: str,
    swiftc: str,
    sdk: str,
    arch: str,
    module_name: str,
    module_cache: Path,
    files: list[str],
) -> None:
    result = run_typecheck(swiftc, sdk, arch, module_name, module_cache, files)
    if result.returncode != 0:
        if result.stderr:
            print(result.stderr, file=sys.stderr, end='' if result.stderr.endswith('\n') else '\n')
        elif result.stdout:
            print(result.stdout, file=sys.stderr, end='' if result.stdout.endswith('\n') else '\n')
        fail(f'positive check [{label}] failed with exit code {result.returncode}')
    print(f'PASS positive [{label}] ({len(files)} files)')


def check_negative(
    label: str,
    forbidden_type: str,
    probe_path: Path,
    probe_source: str,
    swiftc: str,
    sdk: str,
    arch: str,
    module_name: str,
    module_cache: Path,
    base_files: list[str],
) -> None:
    probe_path.write_text(probe_source, encoding='utf-8')
    result = run_typecheck(swiftc, sdk, arch, module_name, module_cache, [*base_files, str(probe_path)])
    if result.returncode == 0:
        fail(
            f'negative control [{label}] unexpectedly succeeded (exit 0); '
            f'expected failure referencing {forbidden_type}'
        )
    if forbidden_type not in result.stderr:
        if result.stderr:
            print(result.stderr, file=sys.stderr, end='' if result.stderr.endswith('\n') else '\n')
        fail(
            f'negative control [{label}] failed (exit {result.returncode}), '
            f'but stderr did not mention {forbidden_type!r}'
        )
    print(f'PASS negative [{label}] rejected {forbidden_type} (exit {result.returncode})')


def main() -> int:
    swiftc, sdk, arch = resolve_toolchain()

    core_files = collect_swift_files(ROOT / 'Tivano' / 'Core')
    services_files = collect_swift_files(ROOT / 'Tivano' / 'Services')
    ui_files = collect_swift_files(ROOT / 'Tivano' / 'UI')
    app_model = ROOT / 'Tivano' / 'App' / 'AppModel.swift'

    assert len(core_files) > 0, 'expected at least one .swift file under Tivano/Core'
    assert len(services_files) > 0, 'expected at least one .swift file under Tivano/Services'
    assert len(ui_files) > 0, 'expected at least one .swift file under Tivano/UI'
    assert app_model.is_file(), f'expected {app_model} to exist'

    core_and_services = [*core_files, *services_files]
    core_and_ui = [*core_files, *ui_files]

    with tempfile.TemporaryDirectory(prefix='tivano-layer-boundary-') as temp_dir:
        temp_root = Path(temp_dir)
        cache_env = (os.environ.get('TIVANO_SWIFT_MODULE_CACHE') or '').strip()
        module_cache = Path(cache_env) if cache_env else temp_root / 'ModuleCache'
        probes_dir = temp_root / 'probes'
        module_cache.mkdir(parents=True, exist_ok=True)
        probes_dir.mkdir()

        check_positive(
            'Core',
            swiftc, sdk, arch, 'TivanoCore', module_cache, core_files,
        )
        check_positive(
            'Core + Services',
            swiftc, sdk, arch, 'TivanoCoreServices', module_cache, core_and_services,
        )
        check_positive(
            'Core + UI',
            swiftc, sdk, arch, 'TivanoCoreUI', module_cache, core_and_ui,
        )

        check_negative(
            'Core forbids App',
            'AppModel',
            probes_dir / 'ProbeCoreApp.swift',
            'enum _LayerProbeCore {\n    static func f(_ x: AppModel) {}\n}\n',
            swiftc, sdk, arch, 'TivanoCoreProbeApp', module_cache, core_files,
        )
        check_negative(
            'Core + Services forbids App',
            'AppModel',
            probes_dir / 'ProbeServicesApp.swift',
            'enum _LayerProbeServicesApp {\n    static func f(_ x: AppModel) {}\n}\n',
            swiftc, sdk, arch, 'TivanoCoreServicesProbeApp', module_cache, core_and_services,
        )
        check_negative(
            'Core + Services forbids UI',
            'ChromeCard',
            probes_dir / 'ProbeServicesUI.swift',
            'import SwiftUI\n\nenum _LayerProbeServicesUI {\n    static func f(_ x: ChromeCard<EmptyView>) {}\n}\n',
            swiftc, sdk, arch, 'TivanoCoreServicesProbeUI', module_cache, core_and_services,
        )
        check_negative(
            'Core + UI forbids App',
            'AppModel',
            probes_dir / 'ProbeUIApp.swift',
            'enum _LayerProbeUIApp {\n    static func f(_ x: AppModel) {}\n}\n',
            swiftc, sdk, arch, 'TivanoCoreUIProbeApp', module_cache, core_and_ui,
        )
        check_negative(
            'Core + UI forbids Services',
            'ProviderRegistry',
            probes_dir / 'ProbeUIServices.swift',
            'enum _LayerProbeUIServices {\n    static func f(_ x: ProviderRegistry) {}\n}\n',
            swiftc, sdk, arch, 'TivanoCoreUIProbeServices', module_cache, core_and_ui,
        )

    print('PASS all layer boundary positive and negative checks')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
