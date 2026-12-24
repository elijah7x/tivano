#!/usr/bin/env python3
"""Offline regression checks for adaptive new-thread defaults.

Combines three layers without touching network, Keychain, or user data:
1. Comment-stripped structural assertions across the 11 Swift files that wire
   adaptive new-thread defaults, persistence, fallback resolution, and UI controls.
2. Self-contained negative-control mutations verifying the structural checker and
   declaration extractor fail loudly when key invariants regress.
3. Compiled Swift 6 behavioral tests extracting the real `struct NewThreadModelSelection`
   and `enum NewThreadDefault` declarations from `Tivano/App/AppSettings.swift` and
   compiling them against minimal `ProviderKind` stubs in a temporary directory.
"""
from __future__ import annotations

from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

APP_SETTINGS = "Tivano/App/AppSettings.swift"
APP_MODEL = "Tivano/App/AppModel.swift"
APP_MODEL_CHIMERA = "Tivano/App/AppModel+Chimera.swift"
APP_MODEL_HYDRA = "Tivano/App/AppModel+Hydra.swift"
APP_MODEL_HYDRA_PAIRS = "Tivano/App/AppModel+HydraPairs.swift"
APP_MODEL_PROVIDER_SWITCH = "Tivano/App/AppModel+ProviderSwitch.swift"
EPHEMERAL_RUNNER = "Tivano/App/Control/EphemeralAgentRunner.swift"
SETTINGS_VIEW = "Tivano/App/Views/Settings/SettingsView.swift"
CONVERSATION_SETTINGS = "Tivano/App/Views/Settings/ConversationSettingsPage.swift"
QUICK_CHAT_VIEW = "Tivano/App/QuickChat/QuickChatView.swift"
MODEL_TEAM_ACTIONS = "Tivano/App/Views/Composer/ModelTeamActions.swift"
MODEL_TEAM_PANEL = "Tivano/App/Views/Composer/ModelTeamPanel.swift"

COVERED_FILES = (
    APP_SETTINGS,
    APP_MODEL,
    APP_MODEL_CHIMERA,
    APP_MODEL_HYDRA,
    APP_MODEL_HYDRA_PAIRS,
    APP_MODEL_PROVIDER_SWITCH,
    EPHEMERAL_RUNNER,
    SETTINGS_VIEW,
    CONVERSATION_SETTINGS,
    QUICK_CHAT_VIEW,
    MODEL_TEAM_ACTIONS,
    MODEL_TEAM_PANEL,
)

SHIMS_SWIFT = r'''import Foundation

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex
    case claude
    case opencode
    case grok
    case tivanoCode
    case antigravity
    case dsh

    static let retiredTivanoCodeDefaults: [String: String] = [
        "deepseek": "deepseek-v4-pro",
        "meta": "muse-spark-1.3",
        "zai": "glm-5.3",
    ]

    static let retiredRawValues = [
        "opencodeGo": "opencode",
        "cursor": "grok",
        "deepseek": "tivanoCode",
        "meta": "tivanoCode",
        "zai": "tivanoCode",
    ]

    init?(storedValue raw: String) {
        self.init(rawValue: Self.retiredRawValues[raw] ?? raw)
    }

    static func migratedTivanoCodeModel(_ model: String?, fromRawProvider raw: String?, fillDefault: Bool) -> String? {
        guard let raw, let defaultModel = retiredTivanoCodeDefaults[raw] else { return model }
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return fillDefault ? "\(raw)/\(defaultModel)" : nil
        }
        let prefix = "\(raw)/"
        if trimmed.hasPrefix(prefix) { return trimmed }
        return "\(prefix)\(trimmed)"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let provider = Self(storedValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown provider: \(raw)")
        }
        self = provider
    }
}
'''

MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

/// Pre-adaptive 2-case layout used to verify backward-compatible Codable wire format.
enum LegacyNewThreadDefault: Codable, Hashable {
    case model(NewThreadModelSelection)
    case pair(UUID)
}

func roundTrip(_ value: NewThreadDefault) throws -> NewThreadDefault {
    let data = try JSONEncoder().encode(value)
    return try JSONDecoder().decode(NewThreadDefault.self, from: data)
}

func testCodableRoundTrip() throws {
    let selWithEffort = NewThreadModelSelection(provider: .codex, modelID: "gpt-5.4", effort: "high")
    let selNoEffort = NewThreadModelSelection(provider: .claude, modelID: "claude-sonnet-4-5")
    let pairID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    let cases: [(String, NewThreadDefault)] = [
        (".model(with effort)", .model(selWithEffort)),
        (".model(no effort)", .model(selNoEffort)),
        (".pair(uuid)", .pair(pairID)),
        (".adaptive(nil)", .adaptive(nil)),
        (".adaptive(with effort)", .adaptive(selWithEffort)),
        (".adaptive(no effort)", .adaptive(selNoEffort)),
    ]

    for (label, value) in cases {
        let decoded = try roundTrip(value)
        try require(decoded == value, "Codable round-trip mismatch for \(label): got \(decoded)")
    }

    try require(
        NewThreadDefault.model(selWithEffort) != NewThreadDefault.adaptive(selWithEffort),
        ".model(sel) and .adaptive(sel) must remain distinct"
    )
    try require(
        NewThreadDefault.adaptive(nil) != NewThreadDefault.adaptive(selWithEffort),
        ".adaptive(nil) and .adaptive(sel) must remain distinct"
    )
    let uniqueSet = Set(cases.map { $0.1 })
    try require(uniqueSet.count == cases.count, "expected \(cases.count) distinct Hashable cases, got \(uniqueSet.count)")

    print("PASS NewThreadDefault Codable round-trip for .model, .pair, .adaptive(nil), and .adaptive(sel)")
}

func testLegacyPayloadDecoding() throws {
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()

    let legacyModelWithEffortJSON = #"{"model":{"_0":{"provider":"codex","modelID":"gpt-5.4","effort":"high"}}}"#
    let decodedModelWithEffort = try decoder.decode(NewThreadDefault.self, from: Data(legacyModelWithEffortJSON.utf8))
    let expectedWithEffort = NewThreadModelSelection(provider: .codex, modelID: "gpt-5.4", effort: "high")
    try require(
        decodedModelWithEffort == .model(expectedWithEffort),
        "legacy .model with effort decoded as \(decodedModelWithEffort)"
    )

    let legacyModelNoEffortJSON = #"{"model":{"_0":{"provider":"claude","modelID":"claude-sonnet-4-5"}}}"#
    let decodedModelNoEffort = try decoder.decode(NewThreadDefault.self, from: Data(legacyModelNoEffortJSON.utf8))
    let expectedNoEffort = NewThreadModelSelection(provider: .claude, modelID: "claude-sonnet-4-5", effort: nil)
    try require(
        decodedModelNoEffort == .model(expectedNoEffort),
        "legacy .model without effort decoded as \(decodedModelNoEffort)"
    )

    let legacyRetiredProviderJSON = #"{"model":{"_0":{"provider":"zai","modelID":"glm-5.3"}}}"#
    let decodedRetired = try decoder.decode(NewThreadDefault.self, from: Data(legacyRetiredProviderJSON.utf8))
    let expectedRetired = NewThreadModelSelection(provider: .tivanoCode, modelID: "zai/glm-5.3", effort: nil)
    try require(
        decodedRetired == .model(expectedRetired),
        "legacy .model with retired provider decoded as \(decodedRetired)"
    )

    let legacyPairID = UUID(uuidString: "A1B2C3D4-E5F6-4789-ABCD-EF0123456789")!
    let legacyPairJSON = #"{"pair":{"_0":"A1B2C3D4-E5F6-4789-ABCD-EF0123456789"}}"#
    let decodedPair = try decoder.decode(NewThreadDefault.self, from: Data(legacyPairJSON.utf8))
    try require(
        decodedPair == .pair(legacyPairID),
        "legacy .pair decoded as \(decodedPair)"
    )

    let legacyEncodedModel = try encoder.encode(LegacyNewThreadDefault.model(expectedWithEffort))
    let crossDecodedModel = try decoder.decode(NewThreadDefault.self, from: legacyEncodedModel)
    try require(
        crossDecodedModel == .model(expectedWithEffort),
        "LegacyNewThreadDefault.model payload must decode as NewThreadDefault.model"
    )

    let legacyEncodedPair = try encoder.encode(LegacyNewThreadDefault.pair(legacyPairID))
    let crossDecodedPair = try decoder.decode(NewThreadDefault.self, from: legacyEncodedPair)
    try require(
        crossDecodedPair == .pair(legacyPairID),
        "LegacyNewThreadDefault.pair payload must decode as NewThreadDefault.pair"
    )

    let unknownProviderJSON = #"{"model":{"_0":{"provider":"unknown-provider-99","modelID":"x"}}}"#
    var decodedUnknown = false
    if (try? decoder.decode(NewThreadDefault.self, from: Data(unknownProviderJSON.utf8))) != nil {
        decodedUnknown = true
    }
    try require(!decodedUnknown, "unknown provider in legacy .model payload must fail decoding")

    print("PASS backward-compatible decoding of legacy .model and .pair JSON payloads")
}

func testComputedProperties() throws {
    let sel = NewThreadModelSelection(provider: .codex, modelID: "gpt-5.4", effort: "medium")
    let pairID = UUID(uuidString: "99999999-8888-4777-8666-555555555555")!

    let modelCase = NewThreadDefault.model(sel)
    let pairCase = NewThreadDefault.pair(pairID)
    let adaptiveNilCase = NewThreadDefault.adaptive(nil)
    let adaptiveSelCase = NewThreadDefault.adaptive(sel)

    // modelSelection
    try require(modelCase.modelSelection == sel, ".model(sel).modelSelection must return sel")
    try require(adaptiveSelCase.modelSelection == sel, ".adaptive(sel).modelSelection must return sel")
    try require(adaptiveNilCase.modelSelection == nil, ".adaptive(nil).modelSelection must return nil")
    try require(pairCase.modelSelection == nil, ".pair(uuid).modelSelection must return nil")

    // pairID
    try require(pairCase.pairID == pairID, ".pair(uuid).pairID must return uuid")
    try require(modelCase.pairID == nil, ".model(sel).pairID must return nil")
    try require(adaptiveNilCase.pairID == nil, ".adaptive(nil).pairID must return nil")
    try require(adaptiveSelCase.pairID == nil, ".adaptive(sel).pairID must return nil")

    // isAdaptive
    try require(adaptiveNilCase.isAdaptive == true, ".adaptive(nil).isAdaptive must return true")
    try require(adaptiveSelCase.isAdaptive == true, ".adaptive(sel).isAdaptive must return true")
    try require(modelCase.isAdaptive == false, ".model(sel).isAdaptive must return false")
    try require(pairCase.isAdaptive == false, ".pair(uuid).isAdaptive must return false")

    print("PASS NewThreadDefault computed properties (modelSelection, pairID, isAdaptive)")
}

do {
    try testCodableRoundTrip()
    try testLegacyPayloadDecoding()
    try testComputedProperties()
    print("OK: Swift 6 behavioral checks for NewThreadDefault passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter matching ignores literal contents.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_strings: list[str] = []
    interp_depths: list[int] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == "//":
                while i < n and source[i] != "\n":
                    code_chars.append(" ")
                    mask_chars.append(" ")
                    i += 1
                continue
            if two == "/*":
                depth = 1
                code_chars.extend((" ", " "))
                mask_chars.extend((" ", " "))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == "/*":
                        depth += 1
                        code_chars.extend((" ", " "))
                        mask_chars.extend((" ", " "))
                        i += 2
                    elif pair == "*/":
                        depth -= 1
                        code_chars.extend((" ", " "))
                        mask_chars.extend((" ", " "))
                        i += 2
                    else:
                        ch = "\n" if source[i] == "\n" else " "
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if two == "#/":
                code_chars.extend(("#", "/"))
                mask_chars.extend((" ", " "))
                i += 2
                while i < n:
                    if source[i:i + 2] == "/#":
                        code_chars.extend(("/", "#"))
                        mask_chars.extend((" ", " "))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append("\n" if ch == "\n" else " ")
                    i += 1
                continue
            if source[i] == "#":
                hashes = 0
                while i + hashes < n and source[i + hashes] == "#":
                    hashes += 1
                if i + hashes < n and source[i + hashes] == '"':
                    quote_len = 3 if source[i + hashes:i + hashes + 3] == '"""' else 1
                    open_len = hashes + quote_len
                    closer = ('"' * quote_len) + ("#" * hashes)
                    esc = "\\" + ("#" * hashes)
                    code_chars.extend(source[i:i + open_len])
                    mask_chars.extend(" " * open_len)
                    i += open_len
                    while i < n:
                        if source.startswith(esc, i) and i + len(esc) < n:
                            nxt = source[i + len(esc)]
                            code_chars.extend(source[i:i + len(esc) + 1])
                            mask_chars.extend(" " * len(esc))
                            mask_chars.append("\n" if nxt == "\n" else " ")
                            i += len(esc) + 1
                            continue
                        if source.startswith(closer, i):
                            code_chars.extend(closer)
                            mask_chars.extend(" " * len(closer))
                            i += len(closer)
                            break
                        ch = source[i]
                        code_chars.append(ch)
                        mask_chars.append("\n" if ch == "\n" else " ")
                        i += 1
                    continue
            if source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = "multi"
                continue
            if source[i] == '"':
                code_chars.append('"')
                mask_chars.append(" ")
                i += 1
                in_string = "single"
                continue
            ch = source[i]
            if interp_depths:
                if ch == "(":
                    interp_depths[-1] += 1
                elif ch == ")":
                    interp_depths[-1] -= 1
                    if interp_depths[-1] == 0:
                        interp_depths.pop()
                        in_string = interp_strings.pop()
                        code_chars.append(")")
                        mask_chars.append(" ")
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == "multi" and source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = None
                continue
            if in_string == "single" and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(" ")
                i += 1
                in_string = None
                continue
            if source[i] == "\\" and i + 1 < n:
                nxt = source[i + 1]
                if nxt == "(":
                    code_chars.extend(("\\", "("))
                    mask_chars.extend((" ", " "))
                    i += 2
                    interp_strings.append(in_string)
                    interp_depths.append(1)
                    in_string = None
                    continue
                code_chars.extend(("\\", nxt))
                mask_chars.extend((" ", "\n" if nxt == "\n" else " "))
                i += 2
                continue
            ch = source[i]
            if in_string == "single" and ch == "\n":
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append("\n" if ch == "\n" else " ")
            i += 1

    code = "".join(code_chars)
    masked = "".join(mask_chars)
    if len(code) != n or len(masked) != n:
        raise RuntimeError(f"scanner length mismatch: source={n}, code={len(code)}, masked={len(masked)}")
    return code, masked


def find_matching_delim(masked: str, open_index: int, open_char: str, close_char: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise ValueError(f"expected {open_char!r} for {label}")
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f"unbalanced {open_char}{close_char} in {label}")


def extract_block(
    code: str,
    masked: str,
    pattern: str,
    label: str,
    rel: str,
    failures: list[str],
) -> tuple[str, str, int, int] | None:
    """Extract the single brace-balanced block whose opening `{` ends `pattern`."""
    matches = list(re.finditer(pattern, code))
    if len(matches) != 1:
        failures.append(f"{rel}: expected exactly 1 {label}, found {len(matches)}")
        return None
    open_brace = matches[0].end() - 1
    if open_brace < 0 or open_brace >= len(masked) or masked[open_brace] != "{":
        failures.append(f"{rel}: {label} does not open a balanced block")
        return None
    try:
        close_brace = find_matching_delim(masked, open_brace, "{", "}", f"{rel} {label}")
    except ValueError as exc:
        failures.append(f"{rel}: {exc}")
        return None
    return (
        code[open_brace:close_brace + 1],
        masked[open_brace:close_brace + 1],
        open_brace,
        close_brace,
    )


def extract_top_level_decl(raw: str, code: str, masked: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, code))
    if len(matches) != 1:
        raise ValueError(f"{APP_SETTINGS}: expected exactly 1 {label} declaration, found {len(matches)}")
    open_brace = matches[0].end() - 1
    if open_brace < 0 or open_brace >= len(masked) or masked[open_brace] != "{":
        raise ValueError(f"{APP_SETTINGS}: {label} opening brace is not a balanced delimiter")
    close_brace = find_matching_delim(masked, open_brace, "{", "}", f"{APP_SETTINGS} {label}")
    decl = raw[matches[0].start():close_brace + 1]
    if not decl.strip().endswith("}"):
        raise ValueError(f"{APP_SETTINGS}: extracted {label} did not end with '}}'")
    return decl


def require_regex(text: str, pattern: str, message: str, failures: list[str]) -> None:
    if re.search(pattern, text) is None:
        failures.append(message)


def forbid_regex(text: str, pattern: str, message: str, failures: list[str]) -> None:
    if re.search(pattern, text) is not None:
        failures.append(message)


def extract_switch_case_body(switch_code: str, switch_masked: str, case_pattern: str) -> str | None:
    """Return a single switch case's slice inside a brace-delimited switch body."""
    inner_code = switch_code[1:-1]
    inner_masked = switch_masked[1:-1]
    match = re.search(case_pattern, inner_code)
    if match is None:
        return None
    depth = 0
    pos = match.end()
    limit = len(inner_code)
    while pos < limit:
        ch = inner_masked[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        elif depth == 0 and (
            pos == 0 or not (inner_code[pos - 1].isalnum() or inner_code[pos - 1] == "_")
        ) and re.match(r"(?:case|default)\b", inner_code[pos:]):
            break
        pos += 1
    return inner_code[match.start():pos]


def check_app_settings(code: str, masked: str, failures: list[str]) -> None:
    rel = APP_SETTINGS

    key_block = extract_block(code, masked, r"(?m)^\s*private\s+enum\s+Key\s*\{", "private enum Key", rel, failures)
    if key_block is not None:
        key_code, _, _, _ = key_block
        require_regex(
            key_code,
            r'static\s+let\s+chimeraDefaultEnabled\s*=\s*"chimeraDefaultEnabled"',
            f'{rel}: Key must define static let chimeraDefaultEnabled = "chimeraDefaultEnabled"',
            failures,
        )

    prop_block = extract_block(
        code,
        masked,
        r"(?m)^\s*var\s+chimeraDefaultEnabled\s*:\s*Bool\?\s*\{",
        "var chimeraDefaultEnabled: Bool?",
        rel,
        failures,
    )
    if prop_block is not None:
        prop_code, _, _, _ = prop_block
        require_regex(
            prop_code,
            r"defaults\.set\(\s*chimeraDefaultEnabled\s*,\s*forKey:\s*Key\.chimeraDefaultEnabled\s*\)",
            f"{rel}: chimeraDefaultEnabled didSet must persist non-nil Bool to Key.chimeraDefaultEnabled",
            failures,
        )
        require_regex(
            prop_code,
            r"defaults\.removeObject\(\s*forKey:\s*Key\.chimeraDefaultEnabled\s*\)",
            f"{rel}: chimeraDefaultEnabled didSet must remove Key.chimeraDefaultEnabled on nil",
            failures,
        )

    is_chimera_block = extract_block(
        code,
        masked,
        r"(?m)^\s*var\s+isChimeraDefaultEnabled\s*:\s*Bool\s*\{",
        "var isChimeraDefaultEnabled: Bool",
        rel,
        failures,
    )
    if is_chimera_block is not None:
        is_chimera_code, _, _, _ = is_chimera_block
        require_regex(
            is_chimera_code,
            r"\bchimeraDefaultEnabled\s*==\s*true\b",
            f"{rel}: isChimeraDefaultEnabled must check chimeraDefaultEnabled == true",
            failures,
        )

    init_block = extract_block(code, masked, r"(?m)^\s*init\(\)\s*\{", "AppSettings.init()", rel, failures)
    if init_block is not None:
        init_code, init_masked, _, _ = init_block
        require_regex(
            init_code,
            r"\bif\s+earlyLegacyHydraDisabled\s*,\s*loadedNewThreadDefault\?\.pairID\s*!=\s*nil\s*\{",
            f"{rel}: init() earlyLegacyHydraDisabled must clear only pair defaults (preserving non-pair/adaptive)",
            failures,
        )
        matched_legacy_blocks: list[tuple[str, str | None]] = []
        for match in re.finditer(r"\bif\s+legacyHydraDisabled\s*\{", init_code):
            open_brace = match.end() - 1
            if init_masked[open_brace] != "{":
                continue
            try:
                close_brace = find_matching_delim(init_masked, open_brace, "{", "}", f"{rel} legacyHydraDisabled")
            except ValueError as exc:
                failures.append(f"{rel}: {exc}")
                continue
            if_body = init_code[open_brace:close_brace + 1]
            if re.search(r"\bhydraDefaultEnabled\s*=\s*false\b", if_body) is None:
                continue
            else_body: str | None = None
            else_match = re.match(r"\s*else\s*\{", init_code[close_brace + 1:])
            if else_match is not None:
                else_open = close_brace + 1 + else_match.end() - 1
                try:
                    else_close = find_matching_delim(
                        init_masked, else_open, "{", "}", f"{rel} legacyHydraDisabled else"
                    )
                    else_body = init_code[else_open:else_close + 1]
                except ValueError as exc:
                    failures.append(f"{rel}: {exc}")
            matched_legacy_blocks.append((if_body, else_body))

        if len(matched_legacy_blocks) != 1:
            failures.append(
                f"{rel}: expected 1 legacyHydraDisabled block governing hydraDefaultEnabled, "
                f"found {len(matched_legacy_blocks)}"
            )
        else:
            if_body, else_body = matched_legacy_blocks[0]
            require_regex(
                if_body,
                r"\bchimeraDefaultEnabled\s*=\s*false\b",
                f"{rel}: legacyHydraDisabled branch must set chimeraDefaultEnabled = false",
                failures,
            )
            require_regex(
                if_body,
                r"defaults\.set\(\s*false\s*,\s*forKey:\s*Key\.chimeraDefaultEnabled\s*\)",
                f"{rel}: legacyHydraDisabled branch must write false to Key.chimeraDefaultEnabled",
                failures,
            )
            if else_body is None:
                failures.append(f"{rel}: legacyHydraDisabled block must have an else branch")
            else:
                require_regex(
                    else_body,
                    r"\bchimeraDefaultEnabled\s*=\s*defaults\.object\(\s*forKey:\s*Key\.chimeraDefaultEnabled\s*\)\s*as\?\s*Bool(?![ \t]*\?\?)",
                    f"{rel}: legacyHydraDisabled else branch must load optional Bool? chimeraDefaultEnabled without coalescing",
                    failures,
                )

    adopt_families = extract_block(
        code, masked, r"(?m)^\s*func\s+adoptModelFamilies\b[^{]*\{", "adoptModelFamilies", rel, failures
    )
    if adopt_families is not None:
        af_code, _, _, _ = adopt_families
        require_regex(
            af_code,
            r"\bnewThreadDefault\?\.modelSelection\b",
            f"{rel}: adoptModelFamilies must read newThreadDefault?.modelSelection",
            failures,
        )
        require_regex(
            af_code,
            r"\bnewThreadDefault\s*=\s*newThreadDefault\?\.isAdaptive\s*==\s*true\s*\?\s*\.adaptive\(\s*(\w+)\s*\)\s*:\s*\.model\(\s*\1\s*\)",
            f"{rel}: adoptModelFamilies must preserve .adaptive when rewriting newThreadDefault",
            failures,
        )

    adopt_dsh = extract_block(
        code, masked, r"(?m)^\s*private\s+func\s+adoptDshModels\b[^{]*\{", "adoptDshModels", rel, failures
    )
    if adopt_dsh is not None:
        ad_code, _, _, _ = adopt_dsh
        require_regex(
            ad_code,
            r"\bnewThreadDefault\?\.modelSelection\b",
            f"{rel}: adoptDshModels must read newThreadDefault?.modelSelection",
            failures,
        )
        require_regex(
            ad_code,
            r"\bnewThreadDefault\s*=\s*newThreadDefault\?\.isAdaptive\s*==\s*true\s*\?\s*\.adaptive\(\s*(\w+)\s*\)\s*:\s*\.model\(\s*\1\s*\)",
            f"{rel}: adoptDshModels must preserve .adaptive when rewriting newThreadDefault",
            failures,
        )


def check_app_model_chimera(code: str, masked: str, failures: list[str]) -> None:
    rel = APP_MODEL_CHIMERA
    fn = extract_block(code, masked, r"(?m)^\s*func\s+setChimera\b[^{]*\{", "setChimera", rel, failures)
    if fn is None:
        return
    fn_code, fn_masked, _, _ = fn

    on_block = extract_block(fn_code, fn_masked, r"\bif\s+on\s*\{", "setChimera if on", rel, failures)
    if on_block is None:
        return
    on_code, on_masked, _, on_close = on_block
    empty_guard = extract_block(
        on_code, on_masked, r"\bif\s+isEmptyNewChat\s*\{", "setChimera(true) if isEmptyNewChat", rel, failures
    )
    if empty_guard is not None:
        eg_code, _, _, _ = empty_guard
        require_regex(
            eg_code,
            r"\bsettings\.hydraDefaultEnabled\s*=\s*true\b",
            f"{rel}: setChimera(true) must sync settings.hydraDefaultEnabled = true only inside isEmptyNewChat",
            failures,
        )
    require_regex(
        on_code,
        r"\bsettings\.chimeraDefaultEnabled\s*=\s*true\b",
        f"{rel}: setChimera(true) must set settings.chimeraDefaultEnabled = true",
        failures,
    )

    else_match = re.match(r"\s*else\s*\{", fn_code[on_close + 1:])
    if else_match is None:
        failures.append(f"{rel}: setChimera missing else branch for setChimera(false)")
        return
    else_open = on_close + 1 + else_match.end() - 1
    try:
        else_close = find_matching_delim(fn_masked, else_open, "{", "}", f"{rel} setChimera else")
    except ValueError as exc:
        failures.append(f"{rel}: {exc}")
        return
    off_code = fn_code[else_open:else_close + 1]
    require_regex(
        off_code,
        r"\brestoreHydra\(\s*fromChimera:\s*id\s*\)",
        f"{rel}: setChimera(false) must call restoreHydra(fromChimera: id)",
        failures,
    )
    require_regex(
        off_code,
        r"\bsettings\.chimeraDefaultEnabled\s*=\s*false\b",
        f"{rel}: setChimera(false) must set settings.chimeraDefaultEnabled = false",
        failures,
    )


def check_app_model_hydra(code: str, masked: str, failures: list[str]) -> None:
    rel = APP_MODEL_HYDRA
    fn = extract_block(code, masked, r"(?m)^\s*func\s+setHydra\b[^{]*\{", "setHydra", rel, failures)
    if fn is None:
        return
    fn_code, fn_masked, _, _ = fn

    guard_off = extract_block(fn_code, fn_masked, r"\bguard\s+on\s+else\s*\{", "setHydra guard on else", rel, failures)
    if guard_off is None:
        return
    off_code, off_masked, _, off_close = guard_off

    empty_off = extract_block(
        off_code, off_masked, r"\bif\s+isEmptyNewChat\s*\{", "setHydra(false) if isEmptyNewChat", rel, failures
    )
    if empty_off is not None:
        empty_off_code, _, _, _ = empty_off
        require_regex(
            empty_off_code,
            r"\bsettings\.hydraDefaultEnabled\s*=\s*false\b",
            f"{rel}: empty-chat setHydra(false) must set settings.hydraDefaultEnabled = false",
            failures,
        )
        require_regex(
            empty_off_code,
            r"\bsettings\.chimeraDefaultEnabled\s*=\s*false\b",
            f"{rel}: empty-chat setHydra(false) must clear settings.chimeraDefaultEnabled = false",
            failures,
        )

    on_tail = fn_code[off_close + 1:]
    require_regex(
        on_tail,
        r"\$0\.hydraEnabled\s*=\s*true",
        f"{rel}: same-model setHydra(true) must enable $0.hydraEnabled",
        failures,
    )
    require_regex(
        on_tail,
        r"\$0\.chimeraEnabled\s*=\s*false",
        f"{rel}: same-model setHydra(true) must disable $0.chimeraEnabled",
        failures,
    )
    require_regex(
        on_tail,
        r"\bsettings\.lastHydraPairID\s*=\s*nil\b",
        f"{rel}: same-model setHydra(true) must clear settings.lastHydraPairID = nil",
        failures,
    )
    require_regex(
        on_tail,
        r"\bsettings\.chimeraDefaultEnabled\s*=\s*false\b",
        f"{rel}: same-model setHydra(true) must clear settings.chimeraDefaultEnabled = false",
        failures,
    )


def check_app_model_hydra_pairs(code: str, masked: str, failures: list[str]) -> None:
    rel = APP_MODEL_HYDRA_PAIRS
    fn = extract_block(code, masked, r"(?m)^\s*func\s+enterHydraPair\b[^{]*\{", "enterHydraPair", rel, failures)
    if fn is None:
        return
    fn_code, _, _, _ = fn
    require_regex(
        fn_code,
        r"\bsettings\.hydraDefaultEnabled\s*=\s*true\b",
        f"{rel}: enterHydraPair must set settings.hydraDefaultEnabled = true",
        failures,
    )
    require_regex(
        fn_code,
        r"\bsettings\.chimeraDefaultEnabled\s*=\s*false\b",
        f"{rel}: enterHydraPair must clear settings.chimeraDefaultEnabled = false",
        failures,
    )


def check_app_model_provider_switch(code: str, masked: str, failures: list[str]) -> None:
    rel = APP_MODEL_PROVIDER_SWITCH
    fn = extract_block(
        code, masked, r"(?m)^\s*func\s+completeProviderSwitch\b[^{]*\{", "completeProviderSwitch", rel, failures
    )
    if fn is None:
        return
    fn_code, _, _, _ = fn
    require_regex(
        fn_code,
        r"\bsettings\.chimeraDefaultEnabled\s*=\s*thread\.chimeraEnabled\b",
        f"{rel}: completeProviderSwitch must sync settings.chimeraDefaultEnabled = thread.chimeraEnabled",
        failures,
    )
    forbid_regex(
        fn_code,
        r"\bif\s+thread\.chimeraEnabled\s*\{\s*settings\.hydraDefaultEnabled\s*=\s*true\s*\}",
        f"{rel}: completeProviderSwitch must not overwrite settings.hydraDefaultEnabled from a non-empty chat",
        failures,
    )


def check_app_model(code: str, masked: str, failures: list[str]) -> None:
    rel = APP_MODEL

    apply_pair = extract_block(
        code, masked, r"(?m)^\s*private\s+func\s+applyPair\b[^{]*\{", "applyPair", rel, failures
    )
    if apply_pair is not None:
        ap_code, _, _, _ = apply_pair
        require_regex(
            ap_code,
            r"\bthread\.hydraEnabled\s*=\s*settings\.hydraDefaultEnabled\b",
            f"{rel}: applyPair must keep thread.hydraEnabled = settings.hydraDefaultEnabled",
            failures,
        )
        forbid_regex(
            ap_code,
            r"\bthread\.hydraEnabled\s*=\s*true\b",
            f"{rel}: applyPair must not force thread.hydraEnabled = true",
            failures,
        )
        forbid_regex(
            ap_code,
            r"\bchimeraEnabled\b",
            f"{rel}: applyPair must stay untouched and not mutate chimeraEnabled",
            failures,
        )

    apply_chimera = extract_block(
        code, masked, r"(?m)^\s*private\s+func\s+applyChimera\b[^{]*\{", "applyChimera(to:)", rel, failures
    )
    if apply_chimera is not None:
        ac_code, _, _, _ = apply_chimera
        require_regex(
            ac_code,
            r"\bthread\.chimeraHydraSnapshot\s*=\s*ChimeraHydraSnapshot\s*\([\s\S]*?hydraEnabled:\s*settings\.hydraDefaultEnabled\b",
            f"{rel}: applyChimera(to:) must capture ChimeraHydraSnapshot(hydraEnabled: settings.hydraDefaultEnabled, ...)",
            failures,
        )
        require_regex(
            ac_code,
            r"\bthread\.chimeraEnabled\s*=\s*true\b",
            f"{rel}: applyChimera(to:) must set thread.chimeraEnabled = true",
            failures,
        )
        require_regex(
            ac_code,
            r"\bthread\.hydraEnabled\s*=\s*false\b",
            f"{rel}: applyChimera(to:) must set thread.hydraEnabled = false",
            failures,
        )
        require_regex(
            ac_code,
            r"\bthread\.hydraPairID\s*=\s*nil\b",
            f"{rel}: applyChimera(to:) must clear thread.hydraPairID = nil",
            failures,
        )
        require_regex(
            ac_code,
            r"\bthread\.temporaryHydraPair\s*=\s*nil\b",
            f"{rel}: applyChimera(to:) must clear thread.temporaryHydraPair = nil",
            failures,
        )

    make_thread = extract_block(
        code, masked, r"(?m)^\s*private\s+func\s+makeThread\b[^{]*\{", "makeThread", rel, failures
    )
    if make_thread is None:
        return
    mt_code, mt_masked, _, _ = make_thread

    require_regex(
        mt_code,
        r"\blet\s+forcesChimera\s*=\s*\(\s*projectPair\s*==\s*nil\s*\|\|\s*explicitSelection\s*\)\s*&&\s*modelSelection\?\.isAdaptive\s*==\s*true\b",
        f"{rel}: makeThread must compute forcesChimera from (projectPair == nil || explicitSelection) && modelSelection?.isAdaptive == true",
        failures,
    )

    switch_default = extract_block(
        mt_code, mt_masked, r"\bswitch\s+defaultChoice\s*\{", "makeThread switch defaultChoice", rel, failures
    )
    if switch_default is not None:
        sw_code, sw_masked, _, _ = switch_default
        adaptive_case = extract_switch_case_body(sw_code, sw_masked, r"\bcase\s+\.adaptive\(\s*let\s+selection\s*\)\s*:")
        if adaptive_case is None:
            failures.append(f"{rel}: makeThread switch defaultChoice must handle case .adaptive(let selection):")
        else:
            require_regex(
                adaptive_case,
                r"\bapplyChimera\(\s*to:\s*&thread\s*\)",
                f"{rel}: makeThread case .adaptive(let selection) must call applyChimera(to: &thread)",
                failures,
            )
            require_regex(
                adaptive_case,
                r"\belse\s+if\s+explicitSelection\s*\{\s*projectPair\s*=\s*nil\s*\}",
                f"{rel}: makeThread case .adaptive(let selection) must clear projectPair = nil on explicitSelection fallback",
                failures,
            )

    require_regex(
        mt_code,
        r"\blet\s+recentThread\s*=\s*current\s*==\s*nil[\s\S]{0,160}\!\$0\.isHelper\s*&&\s*\(\s*project\s*!=\s*nil\s*\|\|\s*\$0\.projectID\s*==\s*nil\s*\)",
        f"{rel}: makeThread must compute recentThread for independent adaptive fallback when current == nil",
        failures,
    )
    require_regex(
        mt_code,
        r"\blet\s+recentSubagentThread\s*=\s*current\s*==\s*nil[\s\S]{0,200}\(\s*\$0\.hydraEnabled\s*\|\|\s*\$0\.chimeraEnabled\s*\)",
        f"{rel}: makeThread recentSubagentThread must include $0.chimeraEnabled when current == nil",
        failures,
    )
    require_regex(
        mt_code,
        r"\blet\s+useLastChimera\s*=\s*current\s*==\s*nil\s*&&\s*\(\s*settings\.chimeraDefaultEnabled\s*\?\?\s*\(\s*settings\.lastHydraPairID\s*==\s*nil\s*&&\s*recentThread\?\.chimeraEnabled\s*==\s*true\s*\)\s*\)",
        f"{rel}: makeThread must compute useLastChimera independently of settings.hydraDefaultEnabled when current == nil",
        failures,
    )
    require_regex(
        mt_code,
        r"\blet\s+lastPair\s*=\s*current\s*==\s*nil\s*&&\s*settings\.hydraDefaultEnabled\s*&&\s*!forcesChimera\s*&&\s*!useLastChimera\b",
        f"{rel}: makeThread lastPair must defer when forcesChimera or useLastChimera is true",
        failures,
    )
    require_regex(
        mt_code,
        r"\}\s*else\s+if\s+forcesChimera\s*\{\s*applyChimera\(\s*to:\s*&thread\s*\)\s*\}",
        f"{rel}: makeThread must applyChimera when forcesChimera is true",
        failures,
    )

    carries_block = extract_block(
        mt_code, mt_masked, r"\belse\s+if\s+carriesModel\s*\{", "makeThread else if carriesModel", rel, failures
    )
    if carries_block is not None:
        cm_code, _, _, _ = carries_block
        require_regex(
            cm_code,
            r"\bif\s+current\?\.chimeraEnabled\s*==\s*true\s*\{\s*applyChimera\(\s*to:\s*&thread\s*\)\s*\}",
            f"{rel}: makeThread carriesModel branch must carry current?.chimeraEnabled via applyChimera",
            failures,
        )

    require_regex(
        mt_code,
        r"\}\s*else\s+if\s+current\?\.chimeraEnabled\s*==\s*true\s*\|\|\s*useLastChimera\s*\{\s*applyChimera\(\s*to:\s*&thread\s*\)\s*\}",
        f"{rel}: makeThread must carry current?.chimeraEnabled or useLastChimera via applyChimera",
        failures,
    )


def check_ephemeral_agent_runner(code: str, masked: str, failures: list[str]) -> None:
    rel = EPHEMERAL_RUNNER
    fn = extract_block(
        code, masked, r"(?m)^\s*private\s+func\s+resolveDefaultModel\b[^{]*\{", "resolveDefaultModel", rel, failures
    )
    if fn is None:
        return
    fn_code, _, _, _ = fn
    require_regex(
        fn_code,
        r"\bapp\.settings\.newThreadDefault\?\.modelSelection\b",
        f"{rel}: resolveDefaultModel must read app.settings.newThreadDefault?.modelSelection",
        failures,
    )
    forbid_regex(
        fn_code,
        r"\bcase\s+\.model\b",
        f"{rel}: resolveDefaultModel must not match only .model and skip .adaptive(selection)",
        failures,
    )


def check_settings_view(code: str, masked: str, failures: list[str]) -> None:
    rel = SETTINGS_VIEW
    picker = extract_block(
        code, masked, r"(?m)^\s*struct\s+NewThreadDefaultPicker\b[^{]*\{", "NewThreadDefaultPicker", rel, failures
    )
    if picker is None:
        return
    p_code, _, _, _ = picker

    require_regex(
        p_code,
        r"\blet\s+isAdaptive\s*=\s*selection\?\.isAdaptive\s*\?\?\s*false\b",
        f"{rel}: NewThreadDefaultPicker must derive isAdaptive from selection?.isAdaptive",
        failures,
    )
    require_regex(
        p_code,
        r"NewThreadModelPicker\s*\([\s\S]*?selection:\s*selection\?\.modelSelection\b",
        f"{rel}: NewThreadDefaultPicker must pass selection?.modelSelection to NewThreadModelPicker",
        failures,
    )
    require_regex(
        p_code,
        r"\bif\s+isAdaptive\s*\{\s*select\(\s*\.adaptive\(\s*chosen\s*\)\s*\)\s*\}\s*else\s*\{\s*select\(\s*chosen\.map\(\s*NewThreadDefault\.model\s*\)\s*\)\s*\}",
        f"{rel}: NewThreadDefaultPicker must preserve isAdaptive when picking a model",
        failures,
    )
    require_regex(
        p_code,
        r'Chrome\.localized\(\s*"Adaptive sub-agents"\s*\)',
        f"{rel}: NewThreadDefaultPicker must render the Adaptive sub-agents row",
        failures,
    )
    require_regex(
        p_code,
        r"ChimeraMarkImage\s*\(\s*\)",
        f"{rel}: NewThreadDefaultPicker must render ChimeraMarkImage for Adaptive sub-agents",
        failures,
    )
    require_regex(
        p_code,
        r"SettingsSwitch\(\s*isOn:\s*Binding\([\s\S]*?get:\s*\{\s*isAdaptive\s*\}[\s\S]*?select\(\s*\.adaptive\(\s*selection\?\.modelSelection\s*\)\s*\)[\s\S]*?select\(\s*selection\?\.modelSelection\.map\(\s*NewThreadDefault\.model\s*\)\s*\)",
        f"{rel}: NewThreadDefaultPicker must wire SettingsSwitch to toggle .adaptive while keeping modelSelection",
        failures,
    )
    require_regex(
        p_code,
        r'\.accessibilityLabel\(\s*Text\(\s*"Adaptive sub-agents"\s*\)\s*\)',
        f"{rel}: NewThreadDefaultPicker Adaptive sub-agents switch must set accessibilityLabel",
        failures,
    )


def check_conversation_settings_page(code: str, masked: str, failures: list[str]) -> None:
    rel = CONVERSATION_SETTINGS

    preview = extract_block(
        code, masked, r"(?m)^\s*private\s+struct\s+NewThreadStagePreview\b[^{]*\{", "NewThreadStagePreview", rel, failures
    )
    if preview is not None:
        preview_code, _, _, _ = preview
        require_regex(
            preview_code,
            r'StageCallout\(\s*"Default model and sub-agents"',
            f'{rel}: NewThreadStagePreview StageCallout must read "Default model and sub-agents"',
            failures,
        )

    chip_label = extract_block(
        code, masked, r"(?m)^\s*private\s+struct\s+StageChipLabel\b[^{]*\{", "StageChipLabel", rel, failures
    )
    if chip_label is not None:
        cl_code, cl_masked, _, _ = chip_label
        require_regex(
            cl_code,
            r"\bvar\s+isAdaptive\s*:\s*Bool\s*=\s*false\b",
            f"{rel}: StageChipLabel must declare var isAdaptive: Bool = false",
            failures,
        )
        adaptive_branch = extract_block(
            cl_code, cl_masked, r"\bif\s+isAdaptive\s*\{", "StageChipLabel if isAdaptive", rel, failures
        )
        if adaptive_branch is not None:
            ab_code, _, _, _ = adaptive_branch
            require_regex(
                ab_code,
                r"ChimeraMarkImage\s*\(\s*\)",
                f"{rel}: StageChipLabel isAdaptive badge must render ChimeraMarkImage()",
                failures,
            )
            require_regex(
                ab_code,
                r'Chrome\.localized\(\s*"Adaptive"\s*\)',
                f'{rel}: StageChipLabel isAdaptive badge must render Chrome.localized("Adaptive")',
                failures,
            )

    model_chip = extract_block(
        code, masked, r"(?m)^\s*private\s+struct\s+DefaultModelStageChip\b[^{]*\{", "DefaultModelStageChip", rel, failures
    )
    if model_chip is not None:
        mc_code, mc_masked, _, _ = model_chip
        require_regex(
            mc_code,
            r"\blet\s+isAdaptive\s*=\s*defaultChoice\?\.isAdaptive\s*==\s*true\b",
            f"{rel}: DefaultModelStageChip must compute isAdaptive from defaultChoice?.isAdaptive",
            failures,
        )
        require_regex(
            mc_code,
            r"StageChipLabel\s*\([\s\S]*?isAdaptive:\s*isAdaptive\b",
            f"{rel}: DefaultModelStageChip must pass isAdaptive to StageChipLabel",
            failures,
        )
        require_regex(
            mc_code,
            r'\.accessibilityLabel\(\s*Text\(\s*"Default model and sub-agents"\s*\)\s*\)',
            f'{rel}: DefaultModelStageChip accessibilityLabel must be "Default model and sub-agents"',
            failures,
        )
        require_regex(
            mc_code,
            r"\blet\s+wasAdaptive\s*=\s*defaultChoice\?\.isAdaptive\s*==\s*true\b",
            f"{rel}: DefaultModelStageChip picker callback must capture wasAdaptive before assigning newThreadDefault",
            failures,
        )
        switch_chosen = extract_block(
            mc_code, mc_masked, r"\bswitch\s+chosen\s*\{", "DefaultModelStageChip switch chosen", rel, failures
        )
        if switch_chosen is not None:
            sw_code, _, _, _ = switch_chosen
            require_regex(
                sw_code,
                r"\bcase\s+\.pair\s*:\s*isPresented\s*=\s*false\b",
                f"{rel}: DefaultModelStageChip must dismiss popover on .pair",
                failures,
            )
            require_regex(
                sw_code,
                r"\bcase\s+nil\s+where\s+!wasAdaptive\s*:\s*isPresented\s*=\s*false\b",
                f"{rel}: DefaultModelStageChip must dismiss on nil only when !wasAdaptive",
                failures,
            )
            require_regex(
                sw_code,
                r"\bcase\s+nil\s*,\s*\.model\s*,\s*\.adaptive\s*:\s*break\b",
                f"{rel}: DefaultModelStageChip must keep popover open when toggling adaptive off or choosing model/adaptive",
                failures,
            )
            forbid_regex(
                sw_code,
                r"\bcase\s+nil\s*:\s*isPresented\s*=\s*false\b",
                f"{rel}: DefaultModelStageChip must not unconditionally dismiss on nil",
                failures,
            )


def check_quick_chat_view(code: str, masked: str, failures: list[str]) -> None:
    rel = QUICK_CHAT_VIEW
    picker = extract_block(
        code, masked, r"(?m)^\s*private\s+var\s+modelPicker\s*:\s*some\s+View\s*\{", "modelPicker", rel, failures
    )
    if picker is None:
        return
    p_code, p_masked, _, _ = picker

    badge = extract_block(
        p_code,
        p_masked,
        r"\bif\s+previewPair\s*==\s*nil\s*&&\s*preview\.chimeraEnabled\s*\{",
        "modelPicker Adaptive badge guard",
        rel,
        failures,
    )
    if badge is not None:
        b_code, _, _, _ = badge
        require_regex(
            b_code,
            r"ChimeraMarkImage\s*\(\s*\)",
            f"{rel}: QuickChatView Adaptive badge must render ChimeraMarkImage()",
            failures,
        )
        require_regex(
            b_code,
            r'Chrome\.localized\(\s*"Adaptive"\s*\)',
            f'{rel}: QuickChatView Adaptive badge must render Chrome.localized("Adaptive")',
            failures,
        )

    require_regex(
        p_code,
        r"\blet\s+effectiveSelection\s*:\s*NewThreadDefault\?\s*=\s*state\.modelOverride\s*\?\?\s*model\.settings\.newThreadDefault\s*\?\?\s*\(\s*previewPair\s*==\s*nil\s*&&\s*preview\.chimeraEnabled\s*\?\s*\.adaptive\(\s*nil\s*\)\s*:\s*nil\s*\)",
        f"{rel}: QuickChatView picker must compute effectiveSelection from modelOverride, settings.newThreadDefault, and preview.chimeraEnabled",
        failures,
    )
    require_regex(
        p_code,
        r"\blet\s+wasAdaptive\s*=\s*effectiveSelection\?\.isAdaptive\s*==\s*true\b",
        f"{rel}: QuickChatView picker callback must capture wasAdaptive from effectiveSelection before assigning state.modelOverride",
        failures,
    )
    switch_sel = extract_block(
        p_code, p_masked, r"\bswitch\s+selection\s*\{", "QuickChatView switch selection", rel, failures
    )
    if switch_sel is not None:
        sw_code, _, _, _ = switch_sel
        require_regex(
            sw_code,
            r"\bcase\s+\.pair\s*:\s*showsModelPicker\s*=\s*false\b",
            f"{rel}: QuickChatView must dismiss model picker on .pair",
            failures,
        )
        require_regex(
            sw_code,
            r"\bcase\s+nil\s+where\s+!wasAdaptive\s*:\s*showsModelPicker\s*=\s*false\b",
            f"{rel}: QuickChatView must dismiss model picker on nil only when !wasAdaptive",
            failures,
        )
        require_regex(
            sw_code,
            r"\bcase\s+nil\s*,\s*\.model\s*,\s*\.adaptive\s*:\s*break\b",
            f"{rel}: QuickChatView must keep model picker open when toggling adaptive off or choosing model/adaptive",
            failures,
        )
        forbid_regex(
            sw_code,
            r"\bcase\s+nil\s*:\s*showsModelPicker\s*=\s*false\b",
            f"{rel}: QuickChatView must not unconditionally dismiss model picker on nil",
            failures,
        )


def check_model_team_actions(code: str, masked: str, failures: list[str]) -> None:
    rel = MODEL_TEAM_ACTIONS
    mode = extract_block(
        code, masked, r"(?m)^\s*func\s+crewMode\(of\s+thread:\s*ChatThread\)[^{]*\{", "crewMode(of:)", rel, failures
    )
    if mode is not None:
        require_regex(
            mode[0],
            r"\bif\s+model\.chimeraIsOn\(thread\)\s*\{\s*return\s+\.adaptive\s*\}",
            f"{rel}: crewMode(of:) must report a chat in Chimera as Adaptive",
            failures,
        )
    adaptive = extract_block(
        code, masked, r"(?m)^\s*func\s+useAdaptive\(\)\s*\{", "useAdaptive()", rel, failures
    )
    if adaptive is None:
        return
    a_code = adaptive[0]
    require_regex(
        a_code,
        r"\bmodel\.setChimera\(\s*true\s*,\s*for:\s*thread\.id\s*\)",
        f"{rel}: useAdaptive() must call model.setChimera(true, for: thread.id)",
        failures,
    )
    require_regex(
        a_code,
        r"\bif\s+!hasHistory\s*,\s*let\s+modelID\s*=\s*thread\.model\s*\{\s*model\.settings\.noteNewChatChoice\(\s*\.model\(\s*ModelPin\(\s*provider:\s*thread\.provider\s*,\s*modelID:\s*modelID\s*\)\s*\)\s*\)\s*\}",
        f"{rel}: useAdaptive() must note lead model choice on empty new chats",
        failures,
    )


def check_model_team_panel(code: str, masked: str, failures: list[str]) -> None:
    rel = MODEL_TEAM_PANEL
    segments = re.findall(r'\bsegment\(\s*\.adaptive\s*,\s*title:\s*"Adaptive"', code)
    if len(segments) != 1:
        failures.append(f"{rel}: expected exactly 1 Adaptive segment, found {len(segments)}")
    require_regex(
        code,
        r"\bcase\s+\.adaptive\s*:\s*actions\.useAdaptive\(\)",
        f"{rel}: choosing Adaptive must call actions.useAdaptive()",
        failures,
    )


def check_structure(sources: dict[str, str]) -> list[str]:
    failures: list[str] = []
    checkers = (
        (APP_SETTINGS, check_app_settings),
        (APP_MODEL_CHIMERA, check_app_model_chimera),
        (APP_MODEL_HYDRA, check_app_model_hydra),
        (APP_MODEL_HYDRA_PAIRS, check_app_model_hydra_pairs),
        (APP_MODEL_PROVIDER_SWITCH, check_app_model_provider_switch),
        (APP_MODEL, check_app_model),
        (EPHEMERAL_RUNNER, check_ephemeral_agent_runner),
        (SETTINGS_VIEW, check_settings_view),
        (CONVERSATION_SETTINGS, check_conversation_settings_page),
        (QUICK_CHAT_VIEW, check_quick_chat_view),
        (MODEL_TEAM_ACTIONS, check_model_team_actions),
        (MODEL_TEAM_PANEL, check_model_team_panel),
    )
    for rel, checker in checkers:
        raw = sources.get(rel)
        if raw is None:
            failures.append(f"{rel}: missing source text")
            continue
        code, masked = strip_comments_and_mask_strings(raw)
        checker(code, masked, failures)
    return failures


def mutate_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        fail(f"negative control {label!r}: expected 1 occurrence of {old!r}, found {count}")
    return text.replace(old, new, 1)


def run_negative_controls(sources: dict[str, str]) -> None:
    controls: tuple[tuple[str, str, str, str], ...] = (
        (
            APP_SETTINGS,
            "removing chimeraDefaultEnabled UserDefaults persistence",
            "defaults.set(chimeraDefaultEnabled, forKey: Key.chimeraDefaultEnabled)",
            "_ = chimeraDefaultEnabled",
        ),
        (
            APP_SETTINGS,
            "commenting out legacyHydraDisabled chimeraDefaultEnabled write",
            "defaults.set(false, forKey: Key.chimeraDefaultEnabled)",
            "// defaults.set(false, forKey: Key.chimeraDefaultEnabled)",
        ),
        (
            APP_SETTINGS,
            "dropping .adaptive preservation in adoptModelFamilies",
            "newThreadDefault = newThreadDefault?.isAdaptive == true ? .adaptive(adopted) : .model(adopted)",
            "newThreadDefault = .model(adopted)",
        ),
        (
            APP_SETTINGS,
            "dropping .adaptive preservation in adoptDshModels",
            "newThreadDefault = newThreadDefault?.isAdaptive == true ? .adaptive(updated) : .model(updated)",
            "newThreadDefault = .model(updated)",
        ),
        (
            APP_MODEL_CHIMERA,
            "omitting chimeraDefaultEnabled = true in setChimera(true)",
            "settings.chimeraDefaultEnabled = true",
            "// settings.chimeraDefaultEnabled = true",
        ),
        (
            APP_MODEL_CHIMERA,
            "omitting chimeraDefaultEnabled = false in setChimera(false)",
            "settings.chimeraDefaultEnabled = false",
            "// settings.chimeraDefaultEnabled = false",
        ),
        (
            APP_MODEL_HYDRA,
            "omitting chimeraDefaultEnabled = false on empty-chat setHydra(false)",
            "settings.hydraDefaultEnabled = false\n                settings.chimeraDefaultEnabled = false",
            "settings.hydraDefaultEnabled = false",
        ),
        (
            APP_MODEL_HYDRA,
            "omitting chimeraDefaultEnabled = false on same-model setHydra(true)",
            "settings.chimeraDefaultEnabled = false\n        if isEmptyNewChat {",
            "if isEmptyNewChat {",
        ),
        (
            APP_MODEL_HYDRA_PAIRS,
            "omitting chimeraDefaultEnabled = false in enterHydraPair",
            "settings.chimeraDefaultEnabled = false",
            "// settings.chimeraDefaultEnabled = false",
        ),
        (
            APP_MODEL_PROVIDER_SWITCH,
            "omitting chimeraDefaultEnabled sync in completeProviderSwitch",
            "settings.chimeraDefaultEnabled = thread.chimeraEnabled",
            "// settings.chimeraDefaultEnabled = thread.chimeraEnabled",
        ),
        (
            APP_MODEL,
            "applyPair forcing thread.hydraEnabled = true",
            "thread.hydraEnabled = settings.hydraDefaultEnabled",
            "thread.hydraEnabled = true",
        ),
        (
            APP_MODEL,
            "removing forcesChimera computation in makeThread",
            "let forcesChimera = (projectPair == nil || explicitSelection) && modelSelection?.isAdaptive == true",
            "let forcesChimera = false",
        ),
        (
            APP_MODEL,
            "removing explicitSelection projectPair fallback clearing in makeThread",
            "} else if explicitSelection {",
            "} else if false {",
        ),
        (
            APP_MODEL,
            "removing $0.chimeraEnabled from recentSubagentThread in makeThread",
            "($0.hydraEnabled || $0.chimeraEnabled)",
            "($0.hydraEnabled)",
        ),
        (
            APP_MODEL,
            "removing current?.chimeraEnabled handling in makeThread carriesModel branch",
            "if current?.chimeraEnabled == true {",
            "if false {",
        ),
        (
            APP_MODEL,
            "removing current?.chimeraEnabled handling in makeThread fallback branch",
            "} else if current?.chimeraEnabled == true || useLastChimera {",
            "} else if useLastChimera {",
        ),
        (
            EPHEMERAL_RUNNER,
            "reverting EphemeralAgentRunner from newThreadDefault?.modelSelection",
            "if let selection = app.settings.newThreadDefault?.modelSelection,",
            "if case .model(let selection) = app.settings.newThreadDefault,",
        ),
        (
            SETTINGS_VIEW,
            "dropping isAdaptive preservation when picking a model in NewThreadDefaultPicker",
            "select(.adaptive(chosen))",
            "select(chosen.map(NewThreadDefault.model))",
        ),
        (
            CONVERSATION_SETTINGS,
            "dismissing settings popover when toggling adaptive off",
            "case nil where !wasAdaptive:",
            "case nil:",
        ),
        (
            QUICK_CHAT_VIEW,
            "dropping Adaptive badge guard in QuickChatView",
            "if previewPair == nil && preview.chimeraEnabled {",
            "if false {",
        ),
        (
            QUICK_CHAT_VIEW,
            "dismissing quick chat popover when toggling adaptive off",
            "case nil where !wasAdaptive:",
            "case nil:",
        ),
        (
            MODEL_TEAM_ACTIONS,
            "a chat in Chimera not shown as Adaptive in the model panel",
            "if model.chimeraIsOn(thread) { return .adaptive }",
            "if model.chimeraIsOn(thread) { return .same }",
        ),
        (
            MODEL_TEAM_ACTIONS,
            "omitting noteNewChatChoice on empty new chat when choosing Adaptive",
            """        model.setChimera(true, for: thread.id)
        if !hasHistory, let modelID = thread.model {""",
            """        model.setChimera(true, for: thread.id)
        if let modelID = thread.model {""",
        ),
        (
            MODEL_TEAM_PANEL,
            "the Adaptive segment turning on another mode",
            "case .adaptive: actions.useAdaptive()",
            "case .adaptive: actions.useSameModel()",
        ),
    )

    for rel, label, old, new in controls:
        mutated = dict(sources)
        mutated[rel] = mutate_once(sources[rel], old, new, label)
        if not check_structure(mutated):
            fail(f"negative control failed: structural checker did not catch {label!r}")

    # Verify declaration extraction fails loudly when a required declaration is missing.
    missing_enum = mutate_once(
        sources[APP_SETTINGS],
        "enum NewThreadDefault: Codable, Hashable {",
        "enum RenamedThreadDefault: Codable, Hashable {",
        "missing NewThreadDefault declaration",
    )
    missing_code, missing_masked = strip_comments_and_mask_strings(missing_enum)
    try:
        extract_top_level_decl(
            missing_enum,
            missing_code,
            missing_masked,
            r"(?m)^enum\s+NewThreadDefault\b[^{]*\{",
            "enum NewThreadDefault",
        )
    except ValueError:
        pass
    else:
        fail("negative control failed: declaration extractor did not reject missing enum NewThreadDefault")

    print(f"PASS {len(controls) + 1} negative-control mutations caught")


def run_swift_behavioral_checks(settings_raw: str) -> None:
    settings_code, settings_masked = strip_comments_and_mask_strings(settings_raw)
    try:
        model_selection_decl = extract_top_level_decl(
            settings_raw,
            settings_code,
            settings_masked,
            r"(?m)^struct\s+NewThreadModelSelection\b[^{]*\{",
            "struct NewThreadModelSelection",
        )
        new_thread_default_decl = extract_top_level_decl(
            settings_raw,
            settings_code,
            settings_masked,
            r"(?m)^enum\s+NewThreadDefault\b[^{]*\{",
            "enum NewThreadDefault",
        )
    except ValueError as exc:
        fail(str(exc))

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as exc:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {exc}")

    extracted_swift = (
        "import Foundation\n\n"
        + model_selection_decl
        + "\n\n"
        + new_thread_default_decl
        + "\n"
    )

    with tempfile.TemporaryDirectory(prefix="tivano-new-thread-adaptive-checks-") as temp:
        directory = Path(temp)
        shims_path = directory / "Shims.swift"
        extracted_path = directory / "ExtractedNewThreadDefault.swift"
        main_path = directory / "main.swift"
        binary = directory / "new-thread-adaptive-checks"

        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        extracted_path.write_text(extracted_swift, encoding="utf-8")
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            str(shims_path),
            str(extracted_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run = subprocess.run([str(binary)], cwd=directory, capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled new-thread-adaptive-checks exited with status {run.returncode}")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    sources: dict[str, str] = {}
    for rel in COVERED_FILES:
        path = ROOT / rel
        if not path.is_file():
            fail(f"missing required source file: {rel}")
        sources[rel] = path.read_text(encoding="utf-8")

    failures = check_structure(sources)
    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        return 1
    print(f"PASS structural checks across {len(COVERED_FILES)} Swift files")

    run_negative_controls(sources)
    run_swift_behavioral_checks(sources[APP_SETTINGS])

    print("OK: adaptive new-thread defaults offline checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
