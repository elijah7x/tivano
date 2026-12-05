#!/usr/bin/env python3
"""Offline, read-only checks for scripts/quick_run.sh and ephemeral visual instance guards.

Verifies without touching Keychain, network, xcodebuild, or launching any app:
1. `bash -n scripts/quick_run.sh` passes.
2. `scripts/quick_run.sh --help` (and `-h`) exits 0 without touching `security` or `mkdir`,
   and documents `--website-captures`, `--quit-on-close`, Developer ID signing, and
   non-`/Applications` behavior.
3. `scripts/quick_run.sh` rejects relative and in-checkout `TIVANO_ARTIFACTS_ROOT` values
   before invoking `security` or `mkdir`.
4. Static guards on `scripts/quick_run.sh`: no `install_app.sh`, no `package_local.sh`,
   no executable `/Applications` references, launches with `open -n`, `--website-captures`,
   `--rehearse-sends`, `--quit-on-close`, and enforces Manual Developer ID signing plus
   `codesign --verify --deep --strict` and `codesign -dv --verbose=4` checks.
5. Static Swift source guards for `CaptureRun.quitsWhenLastWindowCloses`,
   `AppDelegate.applicationShouldTerminateAfterLastWindowClosed`, silent/non-blocking
   `CaptureRun.isEnabled` quit handling in `AppDelegate`, `!CaptureRun.isIsolated` guard
   before `UserDefaults.standard` in `AppSettings.appLanguage`, and
   `WindowManager.shared.adoptPreviewWindow(window)` in interactive preview entry points.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
QUICK_RUN = ROOT / 'scripts/quick_run.sh'

CAPTURE_RUN_SWIFT = 'Tivano/Core/Support/CaptureRun.swift'
APP_DELEGATE_SWIFT = 'Tivano/App/AppDelegate.swift'
APP_SETTINGS_SWIFT = 'Tivano/App/AppSettings.swift'
HYDRA_CAPTURES_SWIFT = 'Tivano/App/Captures/ProductCaptures+Hydra.swift'
TIMELINE_STRESS_SWIFT = 'Tivano/App/Captures/TimelineStress.swift'

BASH_TRAP_PRELUDE = (
    'security() { echo "UNEXPECTED_SECURITY_CALL" >&2; exit 99; }; '
    'mkdir() { echo "UNEXPECTED_MKDIR_CALL" >&2; exit 98; }; '
    'xcodebuild() { echo "UNEXPECTED_XCODEBUILD_CALL" >&2; exit 97; }; '
    'open() { echo "UNEXPECTED_OPEN_CALL" >&2; exit 96; }; '
    'source "$0"'
)


def clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0', PYTHONDONTWRITEBYTECODE='1')
    for key in (
        'GIT_DIR',
        'GIT_WORK_TREE',
        'GIT_COMMON_DIR',
        'GIT_INDEX_FILE',
        'TIVANO_ARTIFACTS_ROOT',
    ):
        env.pop(key, None)
    if extra:
        env.update(extra)
    return env


def run_cmd(
    argv: list[str],
    *,
    env: dict[str, str] | None = None,
    timeout: int = 20,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(ROOT),
        env=clean_env(env),
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def non_comment_shell(text: str) -> str:
    return '\n'.join(
        '' if line.lstrip().startswith('#') else line
        for line in text.splitlines()
    )


def strip_shell_comments_and_heredocs(text: str) -> str:
    out: list[str] = []
    heredoc_end: str | None = None
    heredoc_re = re.compile(r"(?<!<)<<(?!<)-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")
    for line in text.splitlines():
        if heredoc_end is not None:
            if line.strip() == heredoc_end:
                heredoc_end = None
            out.append('')
            continue
        if line.lstrip().startswith('#'):
            out.append('')
            continue
        out.append(line)
        match = heredoc_re.search(line)
        if match is not None:
            heredoc_end = match.group(1)
    return '\n'.join(out)


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter matching ignores literal contents.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[list[object]] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == '//':
                while i < n and source[i] != '\n':
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                code_chars.extend((' ', ' '))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        ch = '\n' if source[i] == '\n' else ' '
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if two == '#/':
                code_chars.extend(('#', '/'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        code_chars.extend(('/', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i] == '#':
                hashes = 0
                while i + hashes < n and source[i + hashes] == '#':
                    hashes += 1
                if i + hashes < n and source[i + hashes] == '"':
                    quote_len = 3 if source[i + hashes:i + hashes + 3] == '"""' else 1
                    open_len = hashes + quote_len
                    closer = ('"' * quote_len) + ('#' * hashes)
                    esc = '\\' + ('#' * hashes)
                    code_chars.extend(source[i:i + open_len])
                    mask_chars.extend(' ' * open_len)
                    i += open_len
                    while i < n:
                        if source.startswith(esc, i) and i + len(esc) < n:
                            nxt = source[i + len(esc)]
                            code_chars.extend(source[i:i + len(esc) + 1])
                            mask_chars.extend(' ' * len(esc))
                            mask_chars.append('\n' if nxt == '\n' else ' ')
                            i += len(esc) + 1
                            continue
                        if source.startswith(closer, i):
                            code_chars.extend(closer)
                            mask_chars.extend(' ' * len(closer))
                            i += len(closer)
                            break
                        ch = source[i]
                        code_chars.append(ch)
                        mask_chars.append('\n' if ch == '\n' else ' ')
                        i += 1
                    continue
            if source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = 'single'
                continue
            ch = source[i]
            if interp_stack:
                top = interp_stack[-1]
                depth_val = int(top[1])  # type: ignore[arg-type]
                if ch == '(':
                    top[1] = depth_val + 1
                elif ch == ')':
                    depth_val -= 1
                    top[1] = depth_val
                    if depth_val == 0:
                        in_string = str(interp_stack.pop()[0])
                        code_chars.append(')')
                        mask_chars.append(' ')
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                nxt = source[i + 1]
                if nxt == '(':
                    code_chars.extend(('\\', '('))
                    mask_chars.extend((' ', ' '))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                code_chars.extend(('\\', nxt))
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1

    code = ''.join(code_chars)
    masked = ''.join(mask_chars)
    if len(code) != n or len(masked) != n:
        raise RuntimeError(f'scanner length mismatch: source={n}, code={len(code)}, masked={len(masked)}')
    return code, masked


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(masked: str, open_index: int, open_char: str, close_char: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise ValueError(f'expected {open_char!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_char}{close_char} in {label}')


def find_block_by_pattern(
    code: str, masked: str, pattern: str, label: str
) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f'{label} not found')
    if len(matches) > 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return open_idx, close_idx, code[open_idx:close_idx + 1], masked[open_idx:close_idx + 1]


def find_func_block(
    code: str, masked: str, name: str, label: str
) -> tuple[int, int, str, str]:
    matches = list(re.finditer(r'\bfunc\s+' + re.escape(name) + r'\s*\(', masked))
    if not matches:
        raise ValueError(f'{label} not found')
    if len(matches) > 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    paren_open = matches[0].end() - 1
    paren_close = find_matching_delim(masked, paren_open, '(', ')', f'{label} params')
    brace_open = masked.find('{', paren_close + 1)
    if brace_open < 0:
        raise ValueError(f'{label} has no opening brace')
    brace_close = find_matching_delim(masked, brace_open, '{', '}', f'{label} body')
    return brace_open, brace_close, code[brace_open:brace_close + 1], masked[brace_open:brace_close + 1]


def check_quick_run_syntax_and_cli(failures: list[str]) -> None:
    if not QUICK_RUN.is_file():
        failures.append('scripts/quick_run.sh: file not found')
        return

    # (a) bash -n syntax check
    syntax = run_cmd(['bash', '-n', str(QUICK_RUN)])
    if syntax.returncode != 0:
        detail = syntax.stderr.strip() or syntax.stdout.strip() or f'exit {syntax.returncode}'
        failures.append(f'scripts/quick_run.sh: bash -n failed: {detail}')
        return

    # (b) --help exits 0 and documents --website-captures, --quit-on-close, and non-/Applications behavior
    help_res = run_cmd(['/bin/bash', str(QUICK_RUN), '--help'])
    if help_res.returncode != 0:
        failures.append(
            f'scripts/quick_run.sh --help exited {help_res.returncode}: {help_res.stderr.strip()}'
        )
    else:
        help_text = help_res.stdout
        for token in ('--website-captures', '--quit-on-close', 'Developer ID'):
            if token not in help_text:
                failures.append(f'scripts/quick_run.sh --help output missing {token!r}')
        if not re.search(
            r'(?:without\s+installing\s+into|nothing\s+in|not\s+install(?:ed)?\s+(?:into|in))\s+/Applications',
            help_text,
            re.IGNORECASE,
        ):
            failures.append(
                'scripts/quick_run.sh --help output must document non-/Applications behavior'
            )

    # Confirm -h also exits 0 without touching security/mkdir/xcodebuild/open
    short_help = run_cmd(['/bin/bash', '-c', BASH_TRAP_PRELUDE, str(QUICK_RUN), '-h'])
    if short_help.returncode != 0 or 'UNEXPECTED_' in (short_help.stdout + short_help.stderr):
        failures.append(
            f'scripts/quick_run.sh -h failed or touched trapped commands: '
            f'rc={short_help.returncode} err={short_help.stderr.strip()!r}'
        )

    # (c) Rejects relative and in-checkout TIVANO_ARTIFACTS_ROOT before security or mkdir
    rel_res = run_cmd(
        ['/bin/bash', '-c', BASH_TRAP_PRELUDE, str(QUICK_RUN)],
        env={'TIVANO_ARTIFACTS_ROOT': 'relative/quick-run-artifacts'},
    )
    rel_combined = rel_res.stdout + rel_res.stderr
    if rel_res.returncode != 1 or 'UNEXPECTED_' in rel_combined:
        failures.append(
            f'scripts/quick_run.sh must reject relative TIVANO_ARTIFACTS_ROOT with exit 1 '
            f'before security/mkdir (rc={rel_res.returncode}, out={rel_combined.strip()!r})'
        )
    elif 'absolute' not in rel_res.stderr.lower():
        failures.append(
            f'scripts/quick_run.sh relative TIVANO_ARTIFACTS_ROOT error should mention absolute path: '
            f'{rel_res.stderr.strip()!r}'
        )

    probe_dir = ROOT / '.quick-run-check-nonexistent-artifacts-probe'
    for label, bad_root in (
        ('checkout root', str(ROOT)),
        ('in-checkout subdirectory', str(probe_dir)),
    ):
        in_res = run_cmd(
            ['/bin/bash', '-c', BASH_TRAP_PRELUDE, str(QUICK_RUN)],
            env={'TIVANO_ARTIFACTS_ROOT': bad_root},
        )
        in_combined = in_res.stdout + in_res.stderr
        if in_res.returncode != 1 or 'UNEXPECTED_' in in_combined:
            failures.append(
                f'scripts/quick_run.sh must reject {label} TIVANO_ARTIFACTS_ROOT with exit 1 '
                f'before security/mkdir (rc={in_res.returncode}, out={in_combined.strip()!r})'
            )
        elif 'outside source checkouts' not in in_res.stderr.lower():
            failures.append(
                f'scripts/quick_run.sh {label} error should mention outside source checkouts: '
                f'{in_res.stderr.strip()!r}'
            )
    if probe_dir.exists() or probe_dir.is_symlink():
        failures.append(f'scripts/quick_run.sh unexpectedly created {probe_dir}')


def check_quick_run_static(failures: list[str]) -> None:
    if not QUICK_RUN.is_file():
        return
    raw = QUICK_RUN.read_text(encoding='utf-8')
    non_comment = non_comment_shell(raw)
    exec_code = strip_shell_comments_and_heredocs(raw)

    for forbidden in ('install_app.sh', 'package_local.sh'):
        if forbidden in non_comment:
            failures.append(f'scripts/quick_run.sh must not reference {forbidden}')

    if '/Applications' in exec_code:
        failures.append('scripts/quick_run.sh must not reference or write /Applications in executable code')

    launch_match = re.search(
        r'open\s+-n\s+"\$APP"\s+--args\b[^\n]*--website-captures\b[^\n]*--rehearse-sends\b[^\n]*--quit-on-close\b',
        exec_code,
    )
    if launch_match is None:
        failures.append(
            'scripts/quick_run.sh must launch with open -n "$APP" --args '
            '--website-captures ... --rehearse-sends --quit-on-close'
        )

    required_markers = (
        ('config/dev.xcconfig DEVELOPMENT_TEAM read', r'DEVELOPMENT_TEAM[^\n]*config/dev\.xcconfig'),
        ('10-char team ID validation', r'\^\[A-Z0-9\]\{10\}\$'),
        ('security find-identity codesigning lookup', r'security\s+find-identity\s+-v\s+-p\s+codesigning'),
        ('Developer ID Application 40-char SHA1 filter', r'\[0-9A-F\]\{40\}[^\n]*Developer ID Application:[^\n]*\$TEAM_ID'),
        ('exact single signing identity check', r'\[\s*"\$IDENTITY_COUNT"\s*=\s*1\s*\]'),
        ('CODE_SIGN_STYLE=Manual', r'\bCODE_SIGN_STYLE=Manual\b'),
        ('CODE_SIGN_IDENTITY="$HASH"', r'CODE_SIGN_IDENTITY="\$HASH"'),
        ('DEVELOPMENT_TEAM="$TEAM_ID"', r'DEVELOPMENT_TEAM="\$TEAM_ID"'),
        ('ENABLE_HARDENED_RUNTIME=YES', r'\bENABLE_HARDENED_RUNTIME=YES\b'),
        ('OTHER_CODE_SIGN_FLAGS="--timestamp"', r'OTHER_CODE_SIGN_FLAGS="--timestamp"'),
        ('codesign --verify --deep --strict', r'codesign\s+--verify\s+--deep\s+--strict\b'),
        ('Developer ID designated requirement', r'-R="anchor apple generic and certificate 1\[field\.1\.2\.840\.113635\.100\.6\.2\.6\] and certificate leaf\[field\.1\.2\.840\.113635\.100\.6\.1\.13\] and certificate leaf\[subject\.OU\] = \\"\$TEAM_ID\\" and identifier \\"dev\.tivano\.Tivano\.dev\\""'),
        ('codesign -dv --verbose=4', r'codesign\s+-dv\s+--verbose=4\s+"\$APP"\s+2>&1'),
        ('TeamIdentifier=$TEAM_ID assertion', r'TeamIdentifier=\$TEAM_ID'),
        ('hardened runtime flag assertion', r'flags=\.\*runtime'),
        ('Timestamp= assertion', r'Timestamp='),
    )
    for label, pattern in required_markers:
        if re.search(pattern, exec_code) is None:
            failures.append(f'scripts/quick_run.sh missing {label}')

    # Ordering invariants: help -> path validation -> RUN_DIR check -> security -> mkdir -> xcodebuild -> codesign -> open
    help_pos = exec_code.find('--help')
    ext_pos = exec_code.find('ARTIFACTS_ROOT=$(external_directory')
    run_exists_pos = exec_code.find('[ -e "$RUN_DIR" ]')
    sec_pos = exec_code.find('security find-identity')
    mkdir_parent_pos = exec_code.find('mkdir -p "$RUN_PARENT"')
    mkdir_run_pos = exec_code.find('mkdir "$RUN_DIR"')
    xcodebuild_pos = exec_code.find('xcodebuild ')
    verify_pos = exec_code.find('codesign --verify --deep --strict')
    details_pos = exec_code.find('codesign -dv --verbose=4')
    open_pos = launch_match.start() if launch_match is not None else -1

    if not (0 <= help_pos < ext_pos < run_exists_pos < sec_pos < mkdir_parent_pos < mkdir_run_pos):
        failures.append(
            'scripts/quick_run.sh must validate --help, ARTIFACTS_ROOT, and RUN_DIR '
            'before calling security find-identity, and resolve Developer ID before mkdir'
        )
    if not (0 <= mkdir_run_pos < xcodebuild_pos < verify_pos < details_pos < open_pos):
        failures.append(
            'scripts/quick_run.sh must build with xcodebuild, verify with codesign '
            '(--verify and -dv), and only then launch with open -n'
        )


def check_capture_run_swift(failures: list[str]) -> None:
    loaded = read_swift(CAPTURE_RUN_SWIFT, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, enum_code, enum_masked = find_block_by_pattern(
            code, masked, r'\benum\s+CaptureRun\b[^{]*\{', 'enum CaptureRun'
        )
        _, _, prop_code, _ = find_block_by_pattern(
            enum_code,
            enum_masked,
            r'\bstatic\s+(?:let|var)\s+quitsWhenLastWindowCloses\s*:\s*Bool\s*(?:=\s*)?\{',
            'CaptureRun.quitsWhenLastWindowCloses',
        )
    except ValueError as exc:
        failures.append(f'{CAPTURE_RUN_SWIFT}: {exc}')
        return

    if_m = re.search(r'#if\s+DEBUG\b', prop_code)
    else_m = re.search(r'#else\b', prop_code)
    endif_m = re.search(r'#endif\b', prop_code)
    if not (if_m and else_m and endif_m and if_m.start() < else_m.start() < endif_m.start()):
        failures.append(
            f'{CAPTURE_RUN_SWIFT}: quitsWhenLastWindowCloses must guard behavior with #if DEBUG ... #else ... #endif'
        )
        return

    debug_branch = prop_code[if_m.end():else_m.start()]
    else_branch = prop_code[else_m.end():endif_m.start()].strip()

    if not re.search(r'\bisEnabled\b', debug_branch):
        failures.append(f'{CAPTURE_RUN_SWIFT}: quitsWhenLastWindowCloses #if DEBUG branch must require isEnabled')
    if not re.search(r'\bCommandLine\s*\.\s*arguments\b', debug_branch) or '"--quit-on-close"' not in debug_branch:
        failures.append(
            f'{CAPTURE_RUN_SWIFT}: quitsWhenLastWindowCloses #if DEBUG branch must check CommandLine.arguments for "--quit-on-close"'
        )
    if not re.fullmatch(r'(?:return\s+)?false', else_branch):
        failures.append(
            f'{CAPTURE_RUN_SWIFT}: quitsWhenLastWindowCloses #else branch must return false, got {else_branch!r}'
        )


def extract_save_before_quit_args(masked: str) -> list[tuple[int, str]]:
    calls: list[tuple[int, str]] = []
    for match in re.finditer(r'\bsaveBeforeQuit\s*\(', masked):
        paren_open = match.end() - 1
        try:
            paren_close = find_matching_delim(masked, paren_open, '(', ')', 'saveBeforeQuit(...)')
        except ValueError:
            continue
        inner = masked[paren_open + 1:paren_close]
        arg_m = re.search(r'\bsilently\s*:\s*(.+)$', inner, re.DOTALL)
        arg = arg_m.group(1).strip() if arg_m else ''
        calls.append((match.start(), arg))
    return calls


def is_silent_expr(arg: str, silent_names: set[str]) -> bool:
    if not arg:
        return False
    if arg == 'true':
        return True
    if re.search(r'(?<![!\w.])CaptureRun\s*\.\s*isEnabled\b', arg):
        return True
    for name in silent_names:
        if re.search(r'\b' + re.escape(name) + r'\b', arg):
            return True
    return False


def has_top_level_terminate_return(branch_masked: str) -> bool:
    """Return True if branch_masked (including outer { ... }) has a return .terminateNow/.terminateLater at depth 1."""
    depth = 0
    top_chars: list[str] = []
    for ch in branch_masked:
        if ch == '{':
            depth += 1
            top_chars.append(' ')
        elif ch == '}':
            depth -= 1
            top_chars.append(' ')
        elif depth == 1:
            top_chars.append(ch)
        else:
            top_chars.append(' ')
    top_level = ''.join(top_chars)
    return re.search(r'\breturn\b[^\n;]*\.terminate(?:Now|Later)\b', top_level) is not None


def check_app_delegate_swift(failures: list[str]) -> None:
    loaded = read_swift(APP_DELEGATE_SWIFT, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, delegate_code, delegate_masked = find_block_by_pattern(
            code, masked, r'\bfinal\s+class\s+AppDelegate\b[^{]*\{', 'final class AppDelegate'
        )
    except ValueError as exc:
        failures.append(f'{APP_DELEGATE_SWIFT}: {exc}')
        return

    # 1. applicationShouldTerminateAfterLastWindowClosed
    try:
        _, _, close_code, _ = find_func_block(
            delegate_code,
            delegate_masked,
            'applicationShouldTerminateAfterLastWindowClosed',
            'func applicationShouldTerminateAfterLastWindowClosed',
        )
    except ValueError as exc:
        failures.append(f'{APP_DELEGATE_SWIFT}: {exc}')
    else:
        inner = close_code[1:-1]
        if_m = re.search(r'#if\s+DEBUG\b', inner)
        endif_m = re.search(r'#endif\b', inner)
        if not (if_m and endif_m and if_m.start() < endif_m.start()):
            failures.append(
                f'{APP_DELEGATE_SWIFT}: applicationShouldTerminateAfterLastWindowClosed must guard DEBUG behavior with #if DEBUG ... #endif'
            )
        else:
            between = inner[if_m.end():endif_m.start()]
            else_m = re.search(r'#else\b', between)
            if else_m is not None:
                debug_part = between[:else_m.start()]
                non_debug_part = between[else_m.end():].strip()
                trailing = inner[endif_m.end():].strip()
                if trailing:
                    failures.append(
                        f'{APP_DELEGATE_SWIFT}: unexpected trailing code after #endif in applicationShouldTerminateAfterLastWindowClosed'
                    )
            else:
                debug_part = between
                non_debug_part = inner[endif_m.end():].strip()
            if not re.search(r'\bCaptureRun\s*\.\s*quitsWhenLastWindowCloses\b', debug_part):
                failures.append(
                    f'{APP_DELEGATE_SWIFT}: applicationShouldTerminateAfterLastWindowClosed #if DEBUG branch '
                    'must return/check CaptureRun.quitsWhenLastWindowCloses'
                )
            if not re.fullmatch(r'(?:return\s+)?false', non_debug_part):
                failures.append(
                    f'{APP_DELEGATE_SWIFT}: applicationShouldTerminateAfterLastWindowClosed must return false '
                    f'outside #if DEBUG, got {non_debug_part!r}'
                )

    # 2. CaptureRun.isEnabled silent/non-blocking saveBeforeQuit in applicationShouldTerminate
    try:
        _, _, _, term_masked = find_func_block(
            delegate_code,
            delegate_masked,
            'applicationShouldTerminate',
            'func applicationShouldTerminate',
        )
    except ValueError as exc:
        failures.append(f'{APP_DELEGATE_SWIFT}: {exc}')
        return

    # Collect helper properties / local lets that incorporate CaptureRun.isEnabled
    silent_names: set[str] = set()
    for prop_m in re.finditer(r'\b(?:var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*Bool\s*)?(?:=|\{)', delegate_masked):
        name = prop_m.group(1)
        tail = delegate_masked[prop_m.end() - 1:]
        if tail.startswith('{'):
            try:
                end = find_matching_delim(delegate_masked, prop_m.end() - 1, '{', '}', f'helper {name}')
                snippet = delegate_masked[prop_m.end() - 1:end + 1]
            except ValueError:
                snippet = ''
        else:
            nl = delegate_masked.find('\n', prop_m.end())
            snippet = delegate_masked[prop_m.end():nl if nl >= 0 else len(delegate_masked)]
        if re.search(r'(?<![!\w.])CaptureRun\s*\.\s*isEnabled\b', snippet):
            silent_names.add(name)

    cancel_positions = [m.start() for m in re.finditer(r'\.\s*terminateCancel\b', term_masked)]
    reply_false_positions = [
        m.start() for m in re.finditer(r'\breply\s*\(\s*toApplicationShouldTerminate\s*:\s*false\s*\)', term_masked)
    ]
    first_cancel = min(cancel_positions) if cancel_positions else len(term_masked)

    # Pattern A: dedicated early `if ... CaptureRun.isEnabled ... { ... }` block before `.terminateCancel`
    pattern_a_ok = False
    covered_else_ranges: list[tuple[int, int]] = []
    has_any_capture_silent_save = False

    for if_m in re.finditer(r'(?<!#)\bif\b([^{};]+)\{', term_masked):
        cond = if_m.group(1)
        if not re.search(r'(?<![!\w.])CaptureRun\s*\.\s*isEnabled\b', cond):
            continue
        open_idx = if_m.end() - 1
        try:
            close_idx = find_matching_delim(term_masked, open_idx, '{', '}', 'if CaptureRun.isEnabled')
        except ValueError:
            continue
        branch = term_masked[open_idx:close_idx + 1]
        branch_saves = extract_save_before_quit_args(branch)
        branch_silent_save = bool(branch_saves) and all(is_silent_expr(arg, silent_names) for _, arg in branch_saves)
        branch_no_cancel = (
            re.search(r'\.\s*terminateCancel\b', branch) is None
            and re.search(r'\breply\s*\(\s*toApplicationShouldTerminate\s*:\s*false\s*\)', branch) is None
        )
        if branch_silent_save and branch_no_cancel:
            has_any_capture_silent_save = True
            # Check if an `else { ... }` immediately follows this `if CaptureRun.isEnabled { ... }`
            after = term_masked[close_idx + 1:]
            else_m = re.match(r'\s*else\s*\{', after)
            if else_m is not None:
                else_open = close_idx + 1 + else_m.end() - 1
                try:
                    else_close = find_matching_delim(term_masked, else_open, '{', '}', 'else of if CaptureRun.isEnabled')
                    covered_else_ranges.append((else_open, else_close))
                except ValueError:
                    pass
            if if_m.start() < first_cancel and has_top_level_terminate_return(branch):
                pattern_a_ok = True
                break

    if not pattern_a_ok:
        # Pattern B: every cancel site is either inside an `else` of a silent `if CaptureRun.isEnabled`
        # or explicitly bypassed when `CaptureRun.isEnabled`, AND every non-else `saveBeforeQuit` is silent.
        def in_covered_else(pos: int) -> bool:
            return any(start <= pos <= end for start, end in covered_else_ranges)

        all_saves = extract_save_before_quit_args(term_masked)
        non_else_saves = [(pos, arg) for pos, arg in all_saves if not in_covered_else(pos)]
        if non_else_saves and all(is_silent_expr(arg, silent_names) for _, arg in non_else_saves):
            has_any_capture_silent_save = True

        unprotected_cancels: list[int] = []
        for pos in cancel_positions + reply_false_positions:
            if in_covered_else(pos):
                continue
            window_start = max(0, pos - 240)
            preceding = term_masked[window_start:pos]
            if not re.search(r'\bCaptureRun\s*\.\s*isEnabled\b', preceding):
                unprotected_cancels.append(pos)

        if not (has_any_capture_silent_save and not unprotected_cancels):
            failures.append(
                f'{APP_DELEGATE_SWIFT}: applicationShouldTerminate must run a silent, non-blocking '
                'saveBeforeQuit when CaptureRun.isEnabled (never blocking quit with .terminateCancel '
                'or reply(toApplicationShouldTerminate: false))'
            )


def check_app_settings_swift(failures: list[str]) -> None:
    loaded = read_swift(APP_SETTINGS_SWIFT, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, settings_code, settings_masked = find_block_by_pattern(
            code, masked, r'\bfinal\s+class\s+AppSettings\b[^{]*\{', 'final class AppSettings'
        )
        _, _, lang_code, lang_masked = find_block_by_pattern(
            settings_code,
            settings_masked,
            r'\bvar\s+appLanguage\s*:\s*AppLanguage\s*\{',
            'var appLanguage: AppLanguage',
        )
        _, _, _, didset_masked = find_block_by_pattern(
            lang_code, lang_masked, r'\bdidSet\s*\{', 'appLanguage didSet'
        )
    except ValueError as exc:
        failures.append(f'{APP_SETTINGS_SWIFT}: {exc}')
        return

    std_hits = list(re.finditer(r'\bUserDefaults\s*\.\s*standard\b', didset_masked))
    if not std_hits:
        failures.append(f'{APP_SETTINGS_SWIFT}: appLanguage didSet missing UserDefaults.standard writes')
        return

    first_std = std_hits[0].start()
    last_std = std_hits[-1].end()

    guard_before = re.search(
        r'\bguard\b[^{]*!\s*CaptureRun\s*\.\s*isIsolated\b[^{]*\belse\s*\{[^}]*\breturn\b[^}]*\}',
        didset_masked[:first_std],
    )
    enclosing_if = False
    for if_m in re.finditer(r'(?<!#)\bif\b([^{};]+)\{', didset_masked):
        if if_m.start() >= first_std:
            break
        if re.search(r'!\s*CaptureRun\s*\.\s*isIsolated\b', if_m.group(1)):
            open_idx = if_m.end() - 1
            try:
                close_idx = find_matching_delim(didset_masked, open_idx, '{', '}', 'if !CaptureRun.isIsolated')
            except ValueError:
                continue
            if open_idx < first_std and last_std < close_idx:
                enclosing_if = True
                break

    if guard_before is None and not enclosing_if:
        failures.append(
            f'{APP_SETTINGS_SWIFT}: appLanguage didSet must guard UserDefaults.standard writes '
            'behind !CaptureRun.isIsolated'
        )


def check_preview_adopt(rel: str, func_names: tuple[str, ...], failures: list[str]) -> None:
    loaded = read_swift(rel, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    for name in func_names:
        try:
            _, _, _, body_masked = find_func_block(code, masked, name, f'func {name}')
        except ValueError as exc:
            failures.append(f'{rel}: {exc}')
            continue
        made = re.search(r'\bWindowManager\s*\.\s*shared\s*\.\s*makeCaptureWindow\s*\(', body_masked)
        adopted = re.search(
            r'\bWindowManager\s*\.\s*shared\s*\.\s*adoptPreviewWindow\s*\(\s*window\s*\)',
            body_masked,
        )
        if made is None or adopted is None or adopted.start() <= made.start():
            failures.append(
                f'{rel}: {name} must call WindowManager.shared.adoptPreviewWindow(window) '
                'after makeCaptureWindow(...)'
            )


def main() -> int:
    failures: list[str] = []
    check_quick_run_syntax_and_cli(failures)
    check_quick_run_static(failures)
    check_capture_run_swift(failures)
    check_app_delegate_swift(failures)
    check_app_settings_swift(failures)
    check_preview_adopt(
        HYDRA_CAPTURES_SWIFT,
        ('panelsPreview', 'dshRoutesPreview', 'settingsPagePreview'),
        failures,
    )
    check_preview_adopt(
        TIMELINE_STRESS_SWIFT,
        ('runSubagentPillDemo', 'runSplitReplyDemo'),
        failures,
    )

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: quick_run_checks '
        '(quick_run.sh syntax/help/path-guard/signing/quit-on-close, '
        'CaptureRun/AppDelegate/AppSettings isolation & close-quit guards, '
        'interactive preview adoptPreviewWindow)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
