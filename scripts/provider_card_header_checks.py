#!/usr/bin/env python3
"""Offline check for ProviderCardHeader unification and 1:1 provider icon assets."""
from __future__ import annotations

import json
import math
from pathlib import Path
import re
import struct
import sys
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

COMPONENTS = ROOT / 'Tivano/UI/Common/Components.swift'
SETTINGS_VIEW = ROOT / 'Tivano/App/Views/Settings/SettingsView.swift'
TIVANO_CODE_SETTINGS = ROOT / 'Tivano/App/Views/Settings/TivanoCodeSettingsSection.swift'
MODELS_SETTINGS = ROOT / 'Tivano/App/Views/Settings/ModelsSettingsPage.swift'
PROVIDER_MODEL = ROOT / 'Tivano/Core/Models/Provider.swift'
ASSETS_ROOT = ROOT / 'Tivano/Resources/Assets.xcassets'

PNG_SIGNATURE = b'\x89PNG\r\n\x1a\n'
ASPECT_TOLERANCE = 1e-3

CASE_DECL_RE = re.compile(r'^(?:indirect\s+)?case\s+(.+)$')
CASE_ITEM_RE = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)(?:\s*=\s*"([^"]+)")?$')
ICON_CASE_BRANCH_RE = re.compile(
    r'^case\s+((?:\.[A-Za-z_][A-Za-z0-9_]*)(?:\s*,\s*\.[A-Za-z_][A-Za-z0-9_]*)*)\s*:\s*(?:return\s+)?"([^"]+)"$'
)
ICON_DEFAULT_BRANCH_RE = re.compile(r'^default\s*:\s*(?:return\s+)?"([^"]+)"$')


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding='utf-8')
    except OSError as exc:
        fail(f'cannot read {path.relative_to(ROOT)}: {exc}')
        return ''


def strip_swift_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and nested /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string literal
    contents with spaces so brace matching ignores literal delimiters.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[tuple[str, int]] = []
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
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                in_string = '"""'
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                continue
            ch = source[i]
            if ch == '"':
                in_string = '"'
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                continue
            if interp_stack:
                if ch == '(':
                    outer, depth = interp_stack[-1]
                    interp_stack[-1] = (outer, depth + 1)
                elif ch == ')':
                    outer, depth = interp_stack[-1]
                    depth -= 1
                    if depth == 0:
                        interp_stack.pop()
                        in_string = outer
                    else:
                        interp_stack[-1] = (outer, depth)
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
            continue

        if source[i:i + 2] == r'\(':
            code_chars.extend(('\\', '('))
            mask_chars.extend((' ', ' '))
            interp_stack.append((in_string, 1))
            in_string = None
            i += 2
            continue
        if source[i] == '\\' and i + 1 < n:
            nxt = source[i + 1]
            code_chars.extend(('\\', nxt))
            mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
            i += 2
            continue
        if in_string == '"""' and source[i:i + 3] == '"""':
            code_chars.extend(('"', '"', '"'))
            mask_chars.extend((' ', ' ', ' '))
            in_string = None
            i += 3
            continue
        if in_string == '"' and source[i] == '"':
            code_chars.append('"')
            mask_chars.append(' ')
            in_string = None
            i += 1
            continue
        ch = source[i]
        code_chars.append(ch)
        mask_chars.append('\n' if ch == '\n' else ' ')
        i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def find_unique(source: str, marker: str, label: str) -> int:
    idx = source.find(marker)
    if idx < 0:
        fail(f'missing marker {marker!r} in {label}')
    if source.find(marker, idx + len(marker)) >= 0:
        fail(f'ambiguous marker {marker!r} in {label}')
    return idx


def extract_braced_block(
    source: str,
    header: str,
    label: str,
    include_header: bool = True,
) -> str:
    code, masked = strip_swift_comments_and_mask_strings(source)
    idx = find_unique(code, header, label)
    brace_start = masked.find('{', idx + len(header) - 1)
    if brace_start < 0:
        fail(f'missing opening brace after {header!r} in {label}')
    depth = 0
    for pos in range(brace_start, len(masked)):
        ch = masked[pos]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                if include_header:
                    return code[idx:pos + 1]
                return code[brace_start + 1:pos]
    fail(f'unbalanced braces for {header!r} in {label}')
    return ''


def require_contains(source: str, needle: str, label: str) -> None:
    if needle not in source:
        fail(f'expected {needle!r} in {label}')


def require_absent(source: str, needle: str, label: str) -> None:
    if needle in source:
        fail(f'unexpected {needle!r} in {label}')


def check_provider_card_header_component() -> None:
    rel = str(COMPONENTS.relative_to(ROOT))
    source = read_text(COMPONENTS)
    header_block = extract_braced_block(
        source,
        'struct ProviderCardHeader<Trailing: View>: View',
        rel,
        include_header=True,
    )
    required_tokens = (
        'static var iconSize: CGFloat { 28 }',
        'static var iconSpacing: CGFloat { 12 }',
        'static var leadingPadding: CGFloat { 16 }',
        'static var verticalPadding: CGFloat { 14 }',
        'ProviderIcon(provider: provider, size: Self.iconSize)',
        'HStack(spacing: Self.iconSpacing)',
        '.padding(.leading, Self.leadingPadding)',
        '.padding(.vertical, Self.verticalPadding)',
    )
    label = f'ProviderCardHeader in {rel}'
    for token in required_tokens:
        require_contains(header_block, token, label)
    print('PASS: ProviderCardHeader component defines unified layout and icon metrics')


def check_provider_card_header_sites() -> None:
    settings_rel = str(SETTINGS_VIEW.relative_to(ROOT))
    settings_header = extract_braced_block(
        read_text(SETTINGS_VIEW),
        'private var cardHeaderRow: some View',
        settings_rel,
        include_header=True,
    )
    settings_label = f'cardHeaderRow in {settings_rel}'
    require_contains(settings_header, 'ProviderCardHeader(', settings_label)
    require_absent(settings_header, 'ProviderIcon(', settings_label)
    print('PASS: SettingsView.cardHeaderRow uses ProviderCardHeader without direct ProviderIcon')

    tivano_code_rel = str(TIVANO_CODE_SETTINGS.relative_to(ROOT))
    tivano_code_header = extract_braced_block(
        read_text(TIVANO_CODE_SETTINGS),
        'private func headerRow(endpoints: [BYOKEndpoint], settings: AppSettings) -> some View',
        tivano_code_rel,
        include_header=True,
    )
    tivano_code_label = f'headerRow in {tivano_code_rel}'
    require_contains(tivano_code_header, 'ProviderCardHeader(', tivano_code_label)
    require_absent(tivano_code_header, 'ProviderIcon(', tivano_code_label)
    print('PASS: TivanoCodeSettingsSection.headerRow uses ProviderCardHeader without direct ProviderIcon')

    models_rel = str(MODELS_SETTINGS.relative_to(ROOT))
    models_section = extract_braced_block(
        read_text(MODELS_SETTINGS),
        'struct ProviderModelsSection: View',
        models_rel,
        include_header=True,
    )
    models_lazy = extract_braced_block(
        models_section,
        'LazyVStack(spacing: 0) {',
        f'ProviderModelsSection in {models_rel}',
        include_header=True,
    )
    end_marker = 'if rows.first.map(isGroupHeading) != true'
    end_idx = find_unique(models_lazy, end_marker, f'ProviderModelsSection LazyVStack in {models_rel}')
    models_header_segment = models_lazy[:end_idx]
    models_label = f'ProviderModelsSection header segment in {models_rel}'
    require_contains(models_header_segment, 'ProviderCardHeader(', models_label)
    require_absent(models_header_segment, 'ProviderIcon(', models_label)
    print('PASS: ProviderModelsSection header uses ProviderCardHeader without direct ProviderIcon')


def top_level_lines(body: str) -> list[str]:
    code, masked = strip_swift_comments_and_mask_strings(body)
    chars: list[str] = []
    depth = 0
    for code_ch, mask_ch in zip(code, masked):
        if mask_ch == '{':
            depth += 1
            chars.append(' ')
        elif mask_ch == '}':
            depth -= 1
            chars.append(' ')
        elif depth == 0:
            chars.append(code_ch)
        elif code_ch == '\n':
            chars.append('\n')
        else:
            chars.append(' ')
    return ''.join(chars).splitlines()


def parse_provider_icon_names() -> list[tuple[str, str]]:
    rel = str(PROVIDER_MODEL.relative_to(ROOT))
    source = read_text(PROVIDER_MODEL)
    enum_body = extract_braced_block(
        source,
        'enum ProviderKind:',
        rel,
        include_header=False,
    )

    cases: list[tuple[str, str]] = []
    seen_cases: set[str] = set()
    for line in top_level_lines(enum_body):
        stripped = line.strip()
        decl_match = CASE_DECL_RE.match(stripped)
        if not decl_match:
            continue
        for raw_item in decl_match.group(1).split(','):
            item = raw_item.strip()
            item_match = CASE_ITEM_RE.match(item)
            if not item_match:
                fail(f'unrecognized ProviderKind case declaration {item!r} in {rel}')
            case_name = item_match.group(1)
            raw_value = item_match.group(2) if item_match.group(2) is not None else case_name
            if case_name in seen_cases:
                fail(f'duplicate ProviderKind case {case_name!r} in {rel}')
            seen_cases.add(case_name)
            cases.append((case_name, raw_value))

    if not cases:
        fail(f'no cases found in enum ProviderKind in {rel}')

    icon_name_body = extract_braced_block(
        enum_body,
        'var iconName: String',
        f'enum ProviderKind in {rel}',
        include_header=False,
    )
    switch_body = extract_braced_block(
        icon_name_body,
        'switch self',
        f'ProviderKind.iconName in {rel}',
        include_header=False,
    )

    overrides: dict[str, str] = {}
    default_template: str | None = None
    for raw_line in switch_body.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        case_match = ICON_CASE_BRANCH_RE.match(line)
        if case_match:
            target_icon = case_match.group(2)
            for member in case_match.group(1).split(','):
                case_name = member.strip().lstrip('.')
                if case_name not in seen_cases:
                    fail(f'ProviderKind.iconName references unknown case .{case_name} in {rel}')
                if case_name in overrides:
                    fail(f'duplicate case .{case_name} in ProviderKind.iconName in {rel}')
                overrides[case_name] = target_icon
            continue
        default_match = ICON_DEFAULT_BRANCH_RE.match(line)
        if default_match:
            if default_template is not None:
                fail(f'duplicate default branch in ProviderKind.iconName in {rel}')
            default_template = default_match.group(1)
            continue
        fail(f'unrecognized branch in ProviderKind.iconName in {rel}: {line!r}')

    resolved: list[tuple[str, str]] = []
    for case_name, raw_value in cases:
        if case_name in overrides:
            icon_name = overrides[case_name]
        elif default_template is not None:
            icon_name = default_template.replace(r'\(rawValue)', raw_value)
        else:
            fail(f'ProviderKind.iconName does not cover .{case_name} in {rel}')
        if not icon_name or r'\(' in icon_name:
            fail(f'could not resolve static iconName for .{case_name} in {rel}: {icon_name!r}')
        resolved.append((case_name, icon_name))
    return resolved


def check_square_aspect(width: float, height: float, path: Path) -> None:
    rel = path.relative_to(ROOT)
    if not (math.isfinite(width) and math.isfinite(height)):
        fail(f'non-finite dimensions ({width}x{height}) in {rel}')
    if width <= 0 or height <= 0:
        fail(f'non-positive dimensions ({width}x{height}) in {rel}')
    if abs(width - height) > max(width, height) * ASPECT_TOLERANCE:
        fail(f'non-square provider icon ({width}x{height}) in {rel}')


def validate_png_asset(path: Path) -> None:
    rel = path.relative_to(ROOT)
    try:
        header = path.read_bytes()[:24]
    except OSError as exc:
        fail(f'cannot read PNG {rel}: {exc}')
        return
    if len(header) < 24 or header[:8] != PNG_SIGNATURE or header[12:16] != b'IHDR':
        fail(f'invalid PNG IHDR header in {rel}')
    width, height = struct.unpack('>II', header[16:24])
    check_square_aspect(float(width), float(height), path)


def validate_svg_asset(path: Path) -> None:
    rel = path.relative_to(ROOT)
    try:
        root = ET.fromstring(path.read_text(encoding='utf-8'))
    except (OSError, ET.ParseError) as exc:
        fail(f'invalid SVG XML in {rel}: {exc}')
        return
    local_tag = root.tag.rsplit('}', 1)[-1]
    if local_tag != 'svg':
        fail(f'expected <svg> root element in {rel}, got {root.tag!r}')
    viewbox = root.attrib.get('viewBox')
    if not isinstance(viewbox, str) or not viewbox.strip():
        fail(f'missing viewBox attribute in {rel}')
    parts = [part for part in re.split(r'[\s,]+', viewbox.strip()) if part]
    if len(parts) != 4:
        fail(f'invalid viewBox {viewbox!r} in {rel}: expected 4 numbers')
    try:
        _, _, width, height = (float(part) for part in parts)
    except ValueError as exc:
        fail(f'non-numeric viewBox {viewbox!r} in {rel}: {exc}')
        return
    check_square_aspect(width, height, path)


def check_provider_icon_assets() -> None:
    provider_icons = parse_provider_icon_names()
    validated_files = 0

    for case_name, icon_name in provider_icons:
        imageset_dir = ASSETS_ROOT / f'{icon_name}.imageset'
        if not imageset_dir.is_dir():
            fail(f'missing imageset for ProviderKind.{case_name}: {imageset_dir.relative_to(ROOT)}')
        contents_path = imageset_dir / 'Contents.json'
        if not contents_path.is_file():
            fail(f'missing Contents.json for ProviderKind.{case_name}: {contents_path.relative_to(ROOT)}')
        try:
            contents = json.loads(contents_path.read_text(encoding='utf-8'))
        except (OSError, json.JSONDecodeError) as exc:
            fail(f'invalid JSON in {contents_path.relative_to(ROOT)}: {exc}')
            return
        if not isinstance(contents, dict):
            fail(f'expected JSON object in {contents_path.relative_to(ROOT)}')
        images = contents.get('images')
        if not isinstance(images, list) or not images:
            fail(f'expected non-empty images list in {contents_path.relative_to(ROOT)}')

        filenames: list[str] = []
        for entry in images:
            if not isinstance(entry, dict):
                fail(f'expected image entry object in {contents_path.relative_to(ROOT)}')
            if 'filename' not in entry:
                continue
            filename = entry['filename']
            if not isinstance(filename, str) or not filename.strip():
                fail(f'invalid filename {filename!r} in {contents_path.relative_to(ROOT)}')
            filenames.append(filename)

        if not filenames:
            fail(f'no image filenames referenced in {contents_path.relative_to(ROOT)}')

        for filename in dict.fromkeys(filenames):
            asset_path = imageset_dir / filename
            if not asset_path.is_file():
                fail(
                    f'missing image file referenced by {contents_path.relative_to(ROOT)}: '
                    f'{asset_path.relative_to(ROOT)}'
                )
            suffix = asset_path.suffix.lower()
            if suffix == '.png':
                validate_png_asset(asset_path)
            elif suffix == '.svg':
                validate_svg_asset(asset_path)
            else:
                fail(f'unsupported provider icon format {suffix!r} in {asset_path.relative_to(ROOT)}')
            validated_files += 1

    print(
        f'PASS: {len(provider_icons)} ProviderKind icon imagesets '
        f'({validated_files} image files) verified with 1:1 aspect ratio'
    )


def main() -> None:
    check_provider_card_header_component()
    check_provider_card_header_sites()
    check_provider_icon_assets()
    print('OK: provider_card_header_checks')


if __name__ == '__main__':
    main()
