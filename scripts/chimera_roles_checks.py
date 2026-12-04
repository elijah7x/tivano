#!/usr/bin/env python3
"""Offline checks for Chimera role catalog, difficulty ordering, preset ordering,
and ChimeraRoleProposal JSON parsing.

Compiles Tivano/Core/Models/Chimera.swift directly with swiftc and minimal stubs
(without Provider.swift) into a temporary directory; no App launch, network,
Keychain or user data is touched.
"""
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CHIMERA_SOURCE = ROOT / "Tivano/Core/Models/Chimera.swift"
SETTINGS_SOURCE = ROOT / "Tivano/App/AppSettings.swift"
SETUP_SOURCE = ROOT / "Tivano/App/AppModel+ChimeraSetup.swift"

SHIMS_SWIFT = r'''import Foundation

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex
    case claude
    case opencode
    case grok
    case tivanoCode
    case antigravity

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

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let provider = Self(storedValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown provider: \(raw)")
        }
        self = provider
    }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .opencode: "OpenCode"
        case .grok: "Grok"
        case .tivanoCode: "Tivano Code"
        case .antigravity: "Antigravity"
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct HydraLaunch: Sendable {
    var isChimera = false
    var chimeraPresets: [String] = []
    var chimeraAutoDispatch = false
}

enum HydraPrompts {
    static func v2Policy(_ launch: HydraLaunch) -> String {
        "[Hydra 2] ```hydra [{\"task\": \"sample\"}]"
    }
}
'''

MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func testCatalogAndDifficultyOrdering() throws {
    let all = ChimeraBuiltin.allCases
    let core = ChimeraBuiltin.defaultCoreCases
    let library = ChimeraBuiltin.libraryCases

    try require(all.count == 16, "expected 16 ChimeraBuiltin cases, got \(all.count)")
    try require(core.count == 8, "expected 8 defaultCoreCases, got \(core.count)")
    try require(library.count == 8, "expected 8 libraryCases, got \(library.count)")
    try require(Set(core).isDisjoint(with: Set(library)), "defaultCoreCases and libraryCases must be disjoint")
    try require(Set(core).union(library) == Set(all), "defaultCoreCases + libraryCases must cover allCases")

    let expectedOrder: [ChimeraBuiltin] = [
        .scout, .writer, .researcher, .tester, .builder, .designer, .reviewer, .solver,
        .secops, .data, .performance, .migrator, .media3D, .localizer, .product, .redTeam,
    ]
    try require(all == expectedOrder, "ChimeraBuiltin.allCases order mismatch")

    // Difficulty comparison and metadata
    try require(ChimeraDifficulty.light < ChimeraDifficulty.standard, "light < standard")
    try require(ChimeraDifficulty.standard < ChimeraDifficulty.deep, "standard < deep")
    try require(ChimeraDifficulty.light.dotCount == 1, "light dotCount == 1")
    try require(ChimeraDifficulty.standard.dotCount == 2, "standard dotCount == 2")
    try require(ChimeraDifficulty.deep.dotCount == 3, "deep dotCount == 3")
    for diff in ChimeraDifficulty.allCases {
        try require(!diff.title.isEmpty && !diff.shortTitle.isEmpty && !diff.hint.isEmpty, "difficulty strings must be non-empty")
    }
    try require(ChimeraDifficulty.light.shortTitle == "Light tier", "light shortTitle must avoid Appearance 'Light' key collision")

    // Strict non-decreasing difficulty ordering across defaultCoreCases
    for idx in 1..<core.count {
        let prev = core[idx - 1]
        let curr = core[idx]
        try require(prev.difficulty <= curr.difficulty, "defaultCoreCases difficulty decreased from \(prev) to \(curr)")
        try require(prev.difficultyRank < curr.difficultyRank, "defaultCoreCases difficultyRank not increasing from \(prev) to \(curr)")
    }

    // All difficultyRank values are unique and consistent with difficulty
    let ranks = all.map(\.difficultyRank)
    try require(Set(ranks).count == all.count, "difficultyRank values must be unique")
    for a in all {
        for b in all where a.difficulty < b.difficulty {
            try require(a.difficultyRank < b.difficultyRank, "difficultyRank disagrees with difficulty for \(a) vs \(b)")
        }
    }

    // Category partitioning of library roles
    for role in core {
        try require(role.isDefaultCore && role.libraryCategory == nil, "core role \(role) must have nil libraryCategory")
    }
    for role in library {
        try require(!role.isDefaultCore && role.libraryCategory != nil, "library role \(role) must have a libraryCategory")
    }
    try require(ChimeraBuiltin.libraryCases(in: .engineering) == [.secops, .data, .performance, .migrator], "engineering library cases mismatch")
    try require(ChimeraBuiltin.libraryCases(in: .creative) == [.media3D, .localizer], "creative library cases mismatch")
    try require(ChimeraBuiltin.libraryCases(in: .product) == [.product, .redTeam], "product library cases mismatch")

    // Titles, prompts, icons
    for role in all {
        try require(!role.title.trimmed.isEmpty, "\(role) title must be non-empty")
        try require(!role.defaultPrompt.trimmed.isEmpty, "\(role) defaultPrompt must be non-empty")
        try require(role.defaultPrompt.count <= 220, "\(role) defaultPrompt exceeds 220 chars (\(role.defaultPrompt.count))")
        try require(!role.systemImage.trimmed.isEmpty, "\(role) systemImage must be non-empty")
    }

    print("PASS catalog counts (8 core + 8 library = 16) and difficulty ordering")
}

func testPresetHelpersAndOrdering() throws {
    let customA = ChimeraPreset(name: "Audio", specialty: "Handle audio DSP", pick: ChimeraPick(provider: .claude, model: "sonnet"))
    let customB = ChimeraPreset(name: "Release", specialty: "Draft release notes", pick: nil)
    let customC = ChimeraPreset(name: "Shader", specialty: "Write Metal shaders", pick: ChimeraPick(provider: .codex))

    let scoutFirst = ChimeraPreset(specialty: "Fast scan", pick: ChimeraPick(provider: .claude, model: "haiku"), builtin: .scout)
    let scoutDuplicate = ChimeraPreset(specialty: "Duplicate scout", pick: ChimeraPick(provider: .codex, model: "o3"), builtin: .scout)
    let secopsFirst = ChimeraPreset(specialty: "", pick: ChimeraPick(provider: .codex), builtin: .secops)
    let secopsDuplicate = ChimeraPreset(specialty: "Dup", pick: nil, builtin: .secops)
    let localizer = ChimeraPreset(builtin: .localizer)
    let builder = ChimeraPreset(builtin: .builder)
    let solver = ChimeraPreset(builtin: .solver)
    let redTeam = ChimeraPreset(builtin: .redTeam)

    // Role classification helpers
    try require(scoutFirst.isDefaultCoreRole && !scoutFirst.isLibraryRole && !scoutFirst.isCustomRole && !scoutFirst.isRemovable, "core preset flags")
    try require(secopsFirst.isLibraryRole && !secopsFirst.isDefaultCoreRole && !secopsFirst.isCustomRole && secopsFirst.isRemovable, "library preset flags")
    try require(customA.isCustomRole && !customA.isDefaultCoreRole && !customA.isLibraryRole && customA.isRemovable, "custom preset flags")
    try require(scoutFirst.difficulty == .light && secopsFirst.difficulty == .standard && redTeam.difficulty == .deep && customA.difficulty == nil, "preset difficulty")
    try require(scoutFirst.systemImage == "safari" && customA.systemImage == "plus.square.on.square", "preset systemImage")

    let input: [ChimeraPreset] = [
        customA, redTeam, scoutFirst, localizer, customB,
        scoutDuplicate, builder, secopsFirst, solver, customC, secopsDuplicate,
    ]
    let ordered = ChimeraPreset.ordered(input)

    try require(ordered.count == 9, "expected 9 presets after deduplicating 2 duplicate builtins, got \(ordered.count)")

    let orderedBuiltins = ordered.prefix(6)
    try require(
        orderedBuiltins.compactMap(\.builtin) == [.scout, .localizer, .builder, .secops, .solver, .redTeam],
        "builtins and library roles must sort by difficultyRank"
    )
    try require(orderedBuiltins.first?.id == scoutFirst.id && orderedBuiltins.first?.pick?.provider == .claude, "duplicate builtin must keep first occurrence")
    let orderedSecops = orderedBuiltins.first { $0.builtin == .secops }
    try require(orderedSecops?.id == secopsFirst.id && orderedSecops?.pick?.provider == .codex, "duplicate library builtin must keep first occurrence")

    let orderedCustoms = Array(ordered.dropFirst(6))
    try require(orderedCustoms.map(\.id) == [customA.id, customB.id, customC.id], "custom roles must appear after builtins in original relative order")

    // Legacy Codable compatibility (`role` key fallback, missing `name`/`enabled`)
    let legacyID = UUID()
    let legacyJSON = "{\"id\":\"\(legacyID.uuidString)\",\"role\":\"Legacy specialty\",\"builtin\":\"scout\"}"
    let decodedLegacy = try JSONDecoder().decode(ChimeraPreset.self, from: Data(legacyJSON.utf8))
    try require(decodedLegacy.id == legacyID && decodedLegacy.specialty == "Legacy specialty" && decodedLegacy.builtin == .scout && decodedLegacy.enabled, "legacy ChimeraPreset decoding")

    print("PASS ChimeraPreset helpers, ordering, deduplication and legacy Codable")
}

func testProposalParsing() throws {
    try require(ChimeraRoleProposal.fenceInfo == "chimera-roles", "fenceInfo must be chimera-roles")

    // 1. Top-level array payload: core builtin, library builtin, custom with unknown provider
    let arrayJSON = """
    [
      {
        "builtin": "scout",
        "provider": "claude",
        "model": "claude-haiku-4-5",
        "effort": "low",
        "reason": "Fast read-only scans"
      },
      {
        "builtin": "secops",
        "provider": "codex",
        "effort": "medium",
        "enabled": false,
        "reason": "Deployment checks"
      },
      {
        "name": "Shader Artist",
        "prompt": "Write Metal shaders",
        "provider": "unknown-vendor-99",
        "model": " mystery-1 ",
        "reason": "Custom graphics role"
      }
    ]
    """
    guard let arrayProposal = ChimeraRoleProposal.parse(json: arrayJSON) else {
        throw CheckFailure("failed to parse top-level array proposal")
    }
    try require(arrayProposal.items.count == 3, "expected 3 items in array proposal")

    let first = arrayProposal.items[0]
    try require(first.id == "scout" && first.builtin == .scout, "first item synthesized id from builtin")
    try require(first.provider == .claude && first.model == "claude-haiku-4-5" && first.effort == "low", "first item provider/model/effort")
    try require(first.pick == ChimeraPick(provider: .claude, model: "claude-haiku-4-5", effort: "low"), "first item pick getter")
    try require(first.enabled && first.reason == "Fast read-only scans", "first item defaults and reason")

    let second = arrayProposal.items[1]
    try require(second.id == "secops" && second.builtin == .secops, "library role item")
    try require(second.pick == ChimeraPick(provider: .codex, model: nil, effort: "medium"), "library item pick")
    try require(!second.enabled, "explicit enabled=false respected")

    var third = arrayProposal.items[2]
    try require(third.builtin == nil && !third.id.isEmpty, "custom item synthesized non-empty id")
    try require(third.name == "Shader Artist" && third.prompt == "Write Metal shaders", "custom item name/prompt")
    try require(third.provider == nil && third.pick == nil, "unknown provider must be ignored gracefully")
    try require(third.enabled, "missing enabled defaults to true")

    // Pick setter updates provider/model/effort
    third.pick = ChimeraPick(provider: .antigravity, model: "gemini-pro", effort: "high")
    try require(third.provider == .antigravity && third.model == "gemini-pro" && third.effort == "high", "pick setter updates fields")
    third.pick = nil
    try require(third.provider == nil && third.model == nil && third.effort == nil, "pick setter clears fields on nil")

    // 2. Object payload with "items" key
    let itemsJSON = """
    {
      "items": [
        {"builtin": "builder", "provider": "codex", "model": "gpt-5", "reason": "Daily work"},
        {"builtin": "media3D", "provider": "claude", "model": "claude-sonnet-4-5"},
        {"id": "custom-sql", "name": "BI", "prompt": "Analyze funnels", "provider": "bogus"}
      ]
    }
    """
    guard let itemsProposal = ChimeraRoleProposal.parse(json: itemsJSON) else {
        throw CheckFailure("failed to parse {items:[...]} proposal")
    }
    try require(itemsProposal.items.count == 3, "expected 3 items in {items} proposal")
    try require(itemsProposal.items[0].builtin == .builder && itemsProposal.items[0].provider == .codex, "items[0] core role")
    try require(itemsProposal.items[1].builtin == .media3D && itemsProposal.items[1].provider == .claude, "items[1] library role")
    try require(itemsProposal.items[2].id == "custom-sql" && itemsProposal.items[2].builtin == nil && itemsProposal.items[2].provider == nil, "items[2] custom role with unknown provider")

    // 3. Object payload with "roles" key
    let rolesJSON = """
    {"roles": [{"builtin": "redTeam", "provider": "claude", "model": "claude-opus-4-1"}]}
    """
    guard let rolesProposal = ChimeraRoleProposal.parse(json: rolesJSON) else {
        throw CheckFailure("failed to parse {roles:[...]} proposal")
    }
    try require(rolesProposal.items.count == 1 && rolesProposal.items[0].builtin == .redTeam, "roles key parsed")

    // 4. Codable round-trip
    let encoded = try JSONEncoder().encode(itemsProposal)
    let encodedString = String(decoding: encoded, as: UTF8.self)
    guard let roundTripped = ChimeraRoleProposal.parse(json: encodedString) else {
        throw CheckFailure("failed to re-parse encoded proposal")
    }
    try require(roundTripped == itemsProposal, "ChimeraRoleProposal round-trip equality")

    // 5. Unrecognized built-in IDs and incomplete custom roles are rejected, not turned into empty customs
    let mixedInvalidJSON = """
    [
      {"builtin": "scout", "provider": "claude", "model": "haiku"},
      {"builtin": "nonexistent_role", "provider": "claude", "reason": "Hallucinated built-in"},
      {"name": "Incomplete Custom", "provider": "codex", "reason": "Missing prompt"}
    ]
    """
    guard let mixedProposal = ChimeraRoleProposal.parse(json: mixedInvalidJSON) else {
        throw CheckFailure("mixed proposal with one valid item should parse")
    }
    try require(mixedProposal.items.count == 1 && mixedProposal.items[0].builtin == .scout, "only valid items kept from mixed proposal")
    try require(mixedProposal.rejectedCount == 2, "expected rejectedCount == 2, got \(mixedProposal.rejectedCount)")

    // 6. Malformed, empty, and all-invalid payloads rejected
    let invalidPayloads = [
        "",
        "   \n\t  ",
        "not json at all",
        "{invalid",
        "[]",
        "{}",
        "{\"items\": []}",
        "{\"roles\": []}",
        "{\"other\": [{\"builtin\": \"scout\"}]}",
        "[1, 2, 3]",
        "[{\"builtin\": \"architect\", \"provider\": \"claude\"}]",
        "[{\"name\": \"OnlyName\"}]",
        "[{\"prompt\": \"OnlyPrompt\"}]",
    ]
    for payload in invalidPayloads {
        try require(ChimeraRoleProposal.parse(json: payload) == nil, "expected nil for invalid/empty payload: \(payload)")
    }

    // 7. Trimmed provider and retired provider storedValue mapping
    let trimmedAndRetiredJSON = """
    [
      {"builtin": "scout", "provider": " codex ", "model": "gpt-5", "effort": "high"},
      {"builtin": "builder", "provider": "zai"}
    ]
    """
    guard let trimmedAndRetired = ChimeraRoleProposal.parse(json: trimmedAndRetiredJSON) else {
        throw CheckFailure("failed to parse trimmed and retired provider proposal")
    }
    try require(trimmedAndRetired.items.count == 2, "expected 2 items in trimmed/retired proposal")
    try require(
        trimmedAndRetired.items[0].provider == .codex
            && trimmedAndRetired.items[0].pick == ChimeraPick(provider: .codex, model: "gpt-5", effort: "high"),
        "provider ' codex ' must trim and decode to .codex"
    )
    try require(
        trimmedAndRetired.items[1].provider == .tivanoCode
            && trimmedAndRetired.items[1].model == "zai/glm-5.3",
        "retired provider 'zai' must decode to .tivanoCode"
    )

    print("PASS ChimeraRoleProposal parsing (array, items, roles, trimmed/retired provider, unknown provider, invalid/unrecognized rejection)")
}

func testProposalPickMerge() throws {
    let existing = ChimeraPick(provider: .claude, model: "claude-sonnet-4-5", effort: "medium")
    let proposedWithModel = ChimeraPick(provider: .codex, model: "gpt-5", effort: "high")
    let validatedWithModel = ChimeraPick(provider: .codex, model: "gpt-5", effort: "high")
    let proposedUnknownModel = ChimeraPick(provider: .codex, model: " unknown-model ", effort: "high")
    let proposedProviderOnly = ChimeraPick(provider: .codex, model: nil, effort: "medium")
    let validatedProviderOnly = ChimeraPick(provider: .codex, model: nil, effort: nil)

    try require(
        ChimeraPreset.mergedPick(existing: existing, proposed: nil, validated: nil) == nil,
        "nil proposed pick (follow the lead) must clear existing pick"
    )
    try require(
        ChimeraPreset.mergedPick(existing: existing, proposed: proposedWithModel, validated: nil) == existing,
        "non-nil proposal with nil validated pick must keep existing pick"
    )
    try require(
        ChimeraPreset.mergedPick(existing: existing, proposed: proposedUnknownModel, validated: validatedProviderOnly) == existing,
        "proposal naming an uncatalogued model with nil validated.model must keep existing pick"
    )
    try require(
        ChimeraPreset.mergedPick(existing: existing, proposed: proposedWithModel, validated: validatedWithModel) == validatedWithModel,
        "valid proposed pick with model must replace existing pick"
    )
    try require(
        ChimeraPreset.mergedPick(existing: existing, proposed: proposedProviderOnly, validated: validatedProviderOnly) == validatedProviderOnly,
        "provider-only proposal must replace existing pick"
    )

    print("PASS ChimeraPreset.mergedPick keep-or-replace semantics")
}

do {
    try testCatalogAndDifficultyOrdering()
    try testPresetHelpersAndOrdering()
    try testProposalParsing()
    try testProposalPickMerge()
    print("OK: chimera roles checks passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    if not CHIMERA_SOURCE.is_file():
        fail(f"missing required source file: {CHIMERA_SOURCE.relative_to(ROOT)}")
    if not SETTINGS_SOURCE.is_file():
        fail(f"missing required source file: {SETTINGS_SOURCE.relative_to(ROOT)}")
    if not SETUP_SOURCE.is_file():
        fail(f"missing required source file: {SETUP_SOURCE.relative_to(ROOT)}")

    setup_text = SETUP_SOURCE.read_text(encoding="utf-8")
    helper_call = "ChimeraPreset.mergedPick(existing: updated[idx].pick, proposed: item.pick, validated: pick)"
    if setup_text.count(helper_call) != 2:
        fail(
            f"Tivano/App/AppModel+ChimeraSetup.swift: expected {helper_call!r} in both existing-preset branches, "
            f"found {setup_text.count(helper_call)}"
        )
    if "updated[idx].pick = pick" in setup_text:
        fail("Tivano/App/AppModel+ChimeraSetup.swift must not overwrite existing preset pick directly")

    settings_text = SETTINGS_SOURCE.read_text(encoding="utf-8")
    for marker in (
        'static let chimeraCatalogVersion = "chimeraCatalogVersion"',
        "static let currentChimeraCatalogVersion = 2",
        "ChimeraBuiltin.defaultCoreCases",
        "ChimeraPreset.ordered(",
        "func addLibraryChimeraRole(",
        "func removeChimeraPreset(",
    ):
        if marker not in settings_text:
            fail(f"Tivano/App/AppSettings.swift: missing required marker {marker!r}")

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    with tempfile.TemporaryDirectory(prefix="tivano-chimera-roles-checks-") as temp:
        directory = Path(temp)
        shims_path = directory / "Shims.swift"
        main_path = directory / "main.swift"
        binary = directory / "chimera-roles-checks"
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            str(CHIMERA_SOURCE),
            str(shims_path),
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
            fail(f"compiled chimera-roles-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
