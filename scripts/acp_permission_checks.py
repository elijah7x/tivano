#!/usr/bin/env python3
"""Offline guard: ACP automatic permission approval, option validation, tool kind inference, and ephemeral runner approval policy.

`ACPSession.automaticOption(for:toolCall:options:)` auto-approves read-only tools (`.read`, `.search`)
alongside `.edit` under `.autoAcceptEdits` when targeted paths stay within `workingDirectory` +
`additionalDirectories`, while keeping `.command`, `.web`, `.mcp`, `.agent` and `.other` gated for
explicit approval, honoring `configuration.deniesShell` for `.command` even under `.fullAccess`,
and denying automatic approval under `.supervised`.
`ACPSession.permissionOutcome(for:advertised:)` validates `optionID` against advertised options,
prefers `reject_once` over `reject_always` when declining, and sends `outcome="cancelled"` ONLY
when declining a request that advertised no reject option.
`ACPSession.inferredToolKind(_:)` broadens standard read/search/edit/command/web tool classification
beyond `.dsh`.
`EphemeralAgentRunner.approvalOptionID(for:)` continues to approve only `.fileChange` and
decline/cancel `.command`, `.tool`, `.permissions`, and `.plan`.

Functions are extracted verbatim from their Swift sources (failing loudly on missing
markers or parse errors) and compiled into a minimal Swift test program to verify behavior.
"""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
ACP = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
ACP_CAPABILITIES = ROOT / 'Tivano/Services/Providers/ACPCapabilities.swift'
READ_ONLY_APPROVAL = ROOT / 'Tivano/Core/Support/ShellReadOnlyApproval.swift'
EPHEMERAL = ROOT / 'Tivano/App/Control/EphemeralAgentRunner.swift'

HANDLE_REQUEST_MARKER = 'private func handleRequest(_ id: RPCID, _ method: String, _ params: JSONValue)'
RESOLVE_APPROVAL_MARKER = 'func resolveApproval(_ requestID: String, optionID: String, delivered: @escaping @MainActor (Bool) -> Void)'
PENDING_OPTIONS_MARKER = 'private struct PendingPermissionOptions'
IS_DECLINE_SENTINEL_MARKER = 'private static func isDeclineSentinel(_ optionID: String) -> Bool'
PERMISSION_OUTCOME_MARKER = 'private static func permissionOutcome('
CANONICAL_PATH_MARKER = 'private static func canonicalPathURL(for rawPath: String, baseDirectory: String) -> URL'
TOOL_CALL_PATHS_MARKER = 'private func toolCallPaths(in toolCall: JSONValue?) -> [String]'
ARE_PATHS_ALLOWED_MARKER = 'private func areToolPathsAllowed(_ toolCall: JSONValue?) -> Bool'
AUTOMATIC_OPTION_MARKER = 'private func automaticOption(for kind: ToolCall.Kind, toolCall: JSONValue? = nil, options: [JSONValue]) -> String?'
CLEAN_TITLE_MARKER = 'private static func cleanTitle(_ title: String?) -> String'
INFERRED_KIND_MARKER = 'private static func inferredToolKind(_ title: String?) -> ToolCall.Kind'
DSH_KIND_MARKER = 'private static func dshKind(_ title: String?) -> ToolCall.Kind'
APPROVAL_OPTION_MARKER = 'private static func approvalOptionID(for request: ApprovalRequest) -> String'

SWIFT_TEMPLATE = r'''import Foundation

struct ToolCall {
    enum Kind: String, CaseIterable {
        case command
        case read
        case edit
        case search
        case web
        case mcp
        case agent
        case other
    }
}

enum RuntimeMode: Sendable {
    case supervised
    case autoAcceptEdits
    case auto
    case fullAccess
}

enum InteractionMode: Sendable {
    case build
    case plan
}

enum ProviderKind: String, Sendable {
    case codex
    case claude
    case opencode
    case grok
    case tivanoCode
    case devin
    case antigravity
    case copilot
    case commandcode
    case pi
    case kimi
    case omp
    case dsh
    case minimaxCode
    case zcode
}

enum CommandCodeACP {
    static let modeMap = ACPSessionModeMap(
        plan: "plan",
        supervised: "default",
        autoAcceptEdits: "auto-accept",
        autoAcceptEditsWithoutShell: "default",
        auto: "auto-accept",
        fullAccess: "bypass",
        missingModeMessage: "Command Code did not advertise the requested permission mode. No prompt was sent."
    )
    static let minimumVersion = ACPMinimumVersion(
        major: 1,
        minor: 74,
        patch: 0,
        message: "Command Code needs cmd 1.74.0 or later for Tivano chats. Update Command Code and try again."
    )
    static let unauthenticatedMessage = "Command Code is not signed in."
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum JSONValue: Equatable, ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral {
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(stringLiteral value: String) { self = .string(value) }
    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }

    subscript(key: String) -> JSONValue? {
        guard case .object(let values) = self else { return nil }
        return values[key]
    }

    var string: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var array: [JSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }
}

struct SessionConfiguration {
    var provider: ProviderKind = .opencode
    var deniesShell: Bool
    var additionalDirectories: [String] = []
}

struct PermissionHarness {
    var configuration: SessionConfiguration
    var runtimeMode: RuntimeMode
    var workingDirectory: String = "/tmp/work"

__PENDING_OPTIONS_STRUCT__

__IS_DECLINE_SENTINEL_FN__

__PERMISSION_OUTCOME_FN__

__PERMISSION_PATH_KEYS__

__CANONICAL_PATH_FN__

__TOOL_CALL_PATHS_FN__

__ARE_PATHS_ALLOWED_FN__

__AUTOMATIC_OPTION_FN__

__CLEAN_TITLE_FN__

__INFERRED_KIND_FN__

__DSH_KIND_FN__

    func evaluate(for kind: ToolCall.Kind, toolCall: JSONValue? = nil, options: [JSONValue]) -> String? {
        automaticOption(for: kind, toolCall: toolCall, options: options)
    }

    static func evaluateOutcome(
        optionID: String,
        validIDs: Set<String>,
        rejectOnceID: String?,
        rejectAlwaysID: String?
    ) -> JSONValue? {
        permissionOutcome(
            for: optionID,
            advertised: PendingPermissionOptions(
                validIDs: validIDs,
                rejectOnceID: rejectOnceID,
                rejectAlwaysID: rejectAlwaysID
            )
        )
    }

    static func inferredKind(_ title: String?) -> ToolCall.Kind {
        inferredToolKind(title)
    }

    static func inferredDshKind(_ title: String?) -> ToolCall.Kind {
        dshKind(title)
    }
}

struct ApprovalRequest {
    enum Kind {
        case command
        case fileChange
        case tool
        case permissions
        case plan
    }

    struct Option {
        enum Role {
            case approve
            case approveAlways
            case decline
            case cancel
        }

        var id: String
        var title: String
        var role: Role
    }

    var kind: Kind
    var options: [Option]
}

enum EphemeralApprovalHarness {
__APPROVAL_OPTION_ID_FN__

    static func evaluate(for request: ApprovalRequest) -> String {
        approvalOptionID(for: request)
    }
}

func permissionOption(id: String, kind: String) -> JSONValue {
    .object(["optionId": .string(id), "kind": .string(kind)])
}

func expectOptional(_ actual: String?, _ expected: String?, _ label: String) {
    precondition(actual == expected, "\(label): expected \(String(describing: expected)), got \(String(describing: actual))")
}

func expectString(_ actual: String, _ expected: String, _ label: String) {
    precondition(actual == expected, "\(label): expected \(expected), got \(actual)")
}

@main struct Checks {
    static func main() {
        let bothAllowOptions: [JSONValue] = [
            permissionOption(id: "reject-once", kind: "reject_once"),
            permissionOption(id: "allow-always", kind: "allow_always"),
            permissionOption(id: "allow-once", kind: "allow_once"),
        ]
        let allowAlwaysOnlyOptions: [JSONValue] = [
            permissionOption(id: "reject-once", kind: "reject_once"),
            permissionOption(id: "allow-always", kind: "allow_always"),
        ]
        let rejectOnlyOptions: [JSONValue] = [
            permissionOption(id: "reject-once", kind: "reject_once"),
            permissionOption(id: "reject-always", kind: "reject_always"),
        ]

        let autoAllowedKinds: Set<ToolCall.Kind> = [.edit, .read, .search]
        let manualKinds: Set<ToolCall.Kind> = [.command, .web, .mcp, .agent, .other]
        precondition(
            autoAllowedKinds.union(manualKinds) == Set(ToolCall.Kind.allCases),
            "ToolCall.Kind partition must cover all cases"
        )

        // (a) .autoAcceptEdits + deniesShell=true
        let autoAcceptDenyShell = PermissionHarness(
            configuration: SessionConfiguration(deniesShell: true),
            runtimeMode: .autoAcceptEdits
        )
        for kind in ToolCall.Kind.allCases {
            if autoAllowedKinds.contains(kind) {
                expectOptional(
                    autoAcceptDenyShell.evaluate(for: kind, options: bothAllowOptions),
                    "allow-once",
                    "autoAcceptEdits + deniesShell=true + \(kind.rawValue) (allow_once preferred)"
                )
                expectOptional(
                    autoAcceptDenyShell.evaluate(for: kind, options: allowAlwaysOnlyOptions),
                    "allow-always",
                    "autoAcceptEdits + deniesShell=true + \(kind.rawValue) (allow_always fallback)"
                )
                expectOptional(
                    autoAcceptDenyShell.evaluate(for: kind, options: rejectOnlyOptions),
                    nil,
                    "autoAcceptEdits + deniesShell=true + \(kind.rawValue) (no allow option)"
                )
            } else {
                expectOptional(
                    autoAcceptDenyShell.evaluate(for: kind, options: bothAllowOptions),
                    nil,
                    "autoAcceptEdits + deniesShell=true + \(kind.rawValue)"
                )
                expectOptional(
                    autoAcceptDenyShell.evaluate(for: kind, options: allowAlwaysOnlyOptions),
                    nil,
                    "autoAcceptEdits + deniesShell=true + \(kind.rawValue) (allow_always only)"
                )
            }
        }

        // (b) .autoAcceptEdits + deniesShell=false
        let autoAcceptAllowShell = PermissionHarness(
            configuration: SessionConfiguration(deniesShell: false),
            runtimeMode: .autoAcceptEdits
        )
        for kind in ToolCall.Kind.allCases {
            let expectedBoth: String? = autoAllowedKinds.contains(kind) ? "allow-once" : nil
            let expectedFallback: String? = autoAllowedKinds.contains(kind) ? "allow-always" : nil
            expectOptional(
                autoAcceptAllowShell.evaluate(for: kind, options: bothAllowOptions),
                expectedBoth,
                "autoAcceptEdits + deniesShell=false + \(kind.rawValue) (allow_once)"
            )
            expectOptional(
                autoAcceptAllowShell.evaluate(for: kind, options: allowAlwaysOnlyOptions),
                expectedFallback,
                "autoAcceptEdits + deniesShell=false + \(kind.rawValue) (allow_always)"
            )
        }

        // (c) .supervised denies automatic approval for all ToolCall.Kind values
        for deniesShell in [false, true] {
            let supervised = PermissionHarness(
                configuration: SessionConfiguration(deniesShell: deniesShell),
                runtimeMode: .supervised
            )
            for kind in ToolCall.Kind.allCases {
                expectOptional(
                    supervised.evaluate(for: kind, options: bothAllowOptions),
                    nil,
                    "supervised + deniesShell=\(deniesShell) + \(kind.rawValue)"
                )
            }
        }

        // (d) .fullAccess allows all when deniesShell=false, still blocks .command when deniesShell=true
        let fullAccessAllowShell = PermissionHarness(
            configuration: SessionConfiguration(deniesShell: false),
            runtimeMode: .fullAccess
        )
        for kind in ToolCall.Kind.allCases {
            expectOptional(
                fullAccessAllowShell.evaluate(for: kind, options: bothAllowOptions),
                "allow-once",
                "fullAccess + deniesShell=false + \(kind.rawValue) (allow_once)"
            )
            expectOptional(
                fullAccessAllowShell.evaluate(for: kind, options: allowAlwaysOnlyOptions),
                "allow-always",
                "fullAccess + deniesShell=false + \(kind.rawValue) (allow_always)"
            )
        }

        let fullAccessDenyShell = PermissionHarness(
            configuration: SessionConfiguration(deniesShell: true),
            runtimeMode: .fullAccess
        )
        for kind in ToolCall.Kind.allCases {
            let expectedBoth: String? = (kind == .command) ? nil : "allow-once"
            let expectedFallback: String? = (kind == .command) ? nil : "allow-always"
            expectOptional(
                fullAccessDenyShell.evaluate(for: kind, options: bothAllowOptions),
                expectedBoth,
                "fullAccess + deniesShell=true + \(kind.rawValue) (allow_once)"
            )
            expectOptional(
                fullAccessDenyShell.evaluate(for: kind, options: allowAlwaysOnlyOptions),
                expectedFallback,
                "fullAccess + deniesShell=true + \(kind.rawValue) (allow_always)"
            )
        }

        // (e) EphemeralAgentRunner.approvalOptionID(for:)
        let fullApprovalOptions: [ApprovalRequest.Option] = [
            .init(id: "opt-approve-always", title: "Always", role: .approveAlways),
            .init(id: "opt-approve", title: "Allow", role: .approve),
            .init(id: "opt-cancel", title: "Cancel", role: .cancel),
            .init(id: "opt-decline", title: "Decline", role: .decline),
        ]
        let fallbackApproveOptions: [ApprovalRequest.Option] = [
            .init(id: "opt-approve-always", title: "Always", role: .approveAlways),
            .init(id: "opt-decline", title: "Decline", role: .decline),
        ]
        let fallbackCancelOptions: [ApprovalRequest.Option] = [
            .init(id: "opt-approve", title: "Allow", role: .approve),
            .init(id: "opt-cancel", title: "Cancel", role: .cancel),
        ]

        expectString(
            EphemeralApprovalHarness.evaluate(for: ApprovalRequest(kind: .fileChange, options: fullApprovalOptions)),
            "opt-approve",
            "ephemeral fileChange prefers approve"
        )
        expectString(
            EphemeralApprovalHarness.evaluate(for: ApprovalRequest(kind: .fileChange, options: fallbackApproveOptions)),
            "opt-approve-always",
            "ephemeral fileChange falls back to approveAlways"
        )
        expectString(
            EphemeralApprovalHarness.evaluate(for: ApprovalRequest(kind: .fileChange, options: [])),
            "allow",
            "ephemeral fileChange defaults to allow"
        )

        let declinedKinds: [(String, ApprovalRequest.Kind)] = [
            ("command", .command),
            ("tool", .tool),
            ("permissions", .permissions),
            ("plan", .plan),
        ]
        for (label, kind) in declinedKinds {
            expectString(
                EphemeralApprovalHarness.evaluate(for: ApprovalRequest(kind: kind, options: fullApprovalOptions)),
                "opt-decline",
                "ephemeral \(label) prefers decline"
            )
            expectString(
                EphemeralApprovalHarness.evaluate(for: ApprovalRequest(kind: kind, options: fallbackCancelOptions)),
                "opt-cancel",
                "ephemeral \(label) falls back to cancel"
            )
            expectString(
                EphemeralApprovalHarness.evaluate(for: ApprovalRequest(kind: kind, options: [])),
                "decline",
                "ephemeral \(label) defaults to decline"
            )
        }

        // (f) dshKind and broadened inferredToolKind classification
        precondition(PermissionHarness.inferredDshKind("web_search") == .web, "dshKind(web_search) must be .web")
        precondition(PermissionHarness.inferredDshKind("web_fetch") == .web, "dshKind(web_fetch) must be .web")
        precondition(PermissionHarness.inferredDshKind("glob") == .search && PermissionHarness.inferredDshKind("grep") == .search, "dshKind(glob/grep) must remain .search")
        precondition(PermissionHarness.inferredKind("read_file") == .read, "inferredKind(read_file)")
        precondition(PermissionHarness.inferredKind("view_file") == .read, "inferredKind(view_file)")
        precondition(PermissionHarness.inferredKind("Reading src/main.swift") == .read, "inferredKind(Reading ...)")
        precondition(PermissionHarness.inferredKind("grep_search") == .search, "inferredKind(grep_search)")
        precondition(PermissionHarness.inferredKind("find_by_name") == .search, "inferredKind(find_by_name)")
        precondition(PermissionHarness.inferredKind("list_dir") == .search, "inferredKind(list_dir)")
        precondition(PermissionHarness.inferredKind("write_file") == .edit, "inferredKind(write_file)")
        precondition(PermissionHarness.inferredKind("replace_file_content") == .edit, "inferredKind(replace_file_content)")
        precondition(PermissionHarness.inferredKind("run_command") == .command, "inferredKind(run_command)")
        precondition(PermissionHarness.inferredKind("shell_command") == .command, "inferredKind(shell_command)")
        precondition(PermissionHarness.inferredKind("monitor_command") == .command, "inferredKind(monitor_command)")
        precondition(PermissionHarness.inferredKind("read_directory") == .search, "inferredKind(read_directory)")
        precondition(PermissionHarness.inferredKind("read_url_content") == .web, "inferredKind(read_url_content)")
        precondition(PermissionHarness.inferredKind("custom_mcp_tool") == .other, "inferredKind(custom_mcp_tool)")
        expectOptional(
            autoAcceptDenyShell.evaluate(for: PermissionHarness.inferredDshKind("web_search"), options: bothAllowOptions),
            nil,
            "autoAcceptEdits must not auto-approve dsh web_search"
        )

        // (g) automaticOption path scoping across workingDirectory + additionalDirectories
        let scopedHarness = PermissionHarness(
            configuration: SessionConfiguration(deniesShell: true, additionalDirectories: ["/tmp/extra"]),
            runtimeMode: .autoAcceptEdits,
            workingDirectory: "/tmp/work"
        )
        let inCwdCall: JSONValue = ["rawInput": ["file_path": "/tmp/work/notes.md"]]
        let inExtraCall: JSONValue = ["locations": [["path": "/tmp/extra/ref.md"]]]
        let outsideCall: JSONValue = ["rawInput": ["file_path": "/etc/passwd"]]
        let traversalCall: JSONValue = ["rawInput": ["path": "../secret.txt"]]
        expectOptional(scopedHarness.evaluate(for: .read, toolCall: inCwdCall, options: bothAllowOptions), "allow-once", "read inside cwd allowed")
        expectOptional(scopedHarness.evaluate(for: .search, toolCall: inExtraCall, options: bothAllowOptions), "allow-once", "search inside additionalDirectories allowed")
        expectOptional(scopedHarness.evaluate(for: .read, toolCall: outsideCall, options: bothAllowOptions), nil, "read outside allowed dirs blocked")
        expectOptional(scopedHarness.evaluate(for: .search, toolCall: traversalCall, options: bothAllowOptions), nil, "path traversal outside cwd blocked")

        // (h) permissionOutcome validates advertised options, prefers reject_once, and cancels only when no reject option exists
        let selectedValid = PermissionHarness.evaluateOutcome(
            optionID: "allow-once",
            validIDs: ["allow-once", "reject-once", "reject-always"],
            rejectOnceID: "reject-once",
            rejectAlwaysID: "reject-always"
        )
        precondition(selectedValid?["outcome"]?["outcome"]?.string == "selected" && selectedValid?["outcome"]?["optionId"]?.string == "allow-once", "valid optionID sends selected")

        let sentinelPrefersOnce = PermissionHarness.evaluateOutcome(
            optionID: "decline",
            validIDs: ["allow-once", "reject-once", "reject-always"],
            rejectOnceID: "reject-once",
            rejectAlwaysID: "reject-always"
        )
        precondition(sentinelPrefersOnce?["outcome"]?["outcome"]?.string == "selected" && sentinelPrefersOnce?["outcome"]?["optionId"]?.string == "reject-once", "decline sentinel prefers reject_once over reject_always")

        let sentinelFallsBackAlways = PermissionHarness.evaluateOutcome(
            optionID: "decline",
            validIDs: ["allow-once", "reject-always"],
            rejectOnceID: nil,
            rejectAlwaysID: "reject-always"
        )
        precondition(sentinelFallsBackAlways?["outcome"]?["outcome"]?.string == "selected" && sentinelFallsBackAlways?["outcome"]?["optionId"]?.string == "reject-always", "decline sentinel uses reject_always when no reject_once advertised")

        let sentinelCancelsWhenNoReject = PermissionHarness.evaluateOutcome(
            optionID: "decline",
            validIDs: ["allow-once"],
            rejectOnceID: nil,
            rejectAlwaysID: nil
        )
        precondition(sentinelCancelsWhenNoReject?["outcome"]?["outcome"]?.string == "cancelled", "decline sentinel sends cancelled ONLY when no reject option advertised")

        let unknownOption = PermissionHarness.evaluateOutcome(
            optionID: "unadvertised-id",
            validIDs: ["allow-once", "reject-once"],
            rejectOnceID: "reject-once",
            rejectAlwaysID: nil
        )
        precondition(unknownOption == nil, "unadvertised non-decline optionID must be rejected")

        // (i) .commandcode in .auto runtime mode (autoApprovesReadOnlyShell)
        precondition(ProviderKind.commandcode.acpCapabilities.autoApprovesReadOnlyShell, "commandcode must enable autoApprovesReadOnlyShell")
        precondition(!ProviderKind.kimi.acpCapabilities.autoApprovesReadOnlyShell, "kimi must not enable autoApprovesReadOnlyShell")

        let commandCodeAuto = PermissionHarness(
            configuration: SessionConfiguration(provider: .commandcode, deniesShell: false, additionalDirectories: ["/tmp/extra"]),
            runtimeMode: .auto,
            workingDirectory: "/tmp/work"
        )
        let commandCodeAutoDenyShell = PermissionHarness(
            configuration: SessionConfiguration(provider: .commandcode, deniesShell: true, additionalDirectories: ["/tmp/extra"]),
            runtimeMode: .auto,
            workingDirectory: "/tmp/work"
        )
        let kimiAuto = PermissionHarness(
            configuration: SessionConfiguration(provider: .kimi, deniesShell: false, additionalDirectories: ["/tmp/extra"]),
            runtimeMode: .auto,
            workingDirectory: "/tmp/work"
        )

        // (1) Read-only execute commands inside allowed paths auto-select allow_once.
        let gitStatusCall: JSONValue = ["rawInput": ["command": "git status", "cwd": "/tmp/work"]]
        let lsCall: JSONValue = ["rawInput": ["command": "ls -la", "cwd": "/tmp/extra"]]
        let bareGitStatusCall: JSONValue = ["rawInput": ["command": "git status"]]
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: gitStatusCall, options: bothAllowOptions),
            "allow-once",
            "commandcode .auto read-only git status auto-selects allow_once"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: lsCall, options: bothAllowOptions),
            "allow-once",
            "commandcode .auto read-only ls -la auto-selects allow_once"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: bareGitStatusCall, options: bothAllowOptions),
            "allow-once",
            "commandcode .auto bare git status auto-selects allow_once"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: gitStatusCall, options: allowAlwaysOnlyOptions),
            nil,
            "commandcode .auto read-only shell never falls back to allow_always"
        )
        expectOptional(
            commandCodeAutoDenyShell.evaluate(for: .command, toolCall: gitStatusCall, options: bothAllowOptions),
            nil,
            "commandcode .auto deniesShell=true still blocks read-only shell"
        )

        // (2) Writing commands get no automatic option, so they ask.
        let rmCall: JSONValue = ["rawInput": ["command": "rm -rf build"]]
        let redirectCall: JSONValue = ["rawInput": ["command": "echo x > f"]]
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: rmCall, options: bothAllowOptions),
            nil,
            "commandcode .auto writing rm -rf build asks"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: redirectCall, options: bothAllowOptions),
            nil,
            "commandcode .auto redirection echo x > f asks"
        )
        // Commands the working-tree snapshot heuristic counts as reading but that change
        // state elsewhere or start another program: an approval must still ask.
        for command in [
            "git branch -D feature", "git branch new-branch", "git config --global user.name x",
            "git tag -d v1", "git remote add other https://example.invalid/r.git", "git reflog expire --all",
            "git -C /tmp status", "git -c core.pager=sh log", "git diff --output=patch.diff",
            "git grep -O foo", "command rm -rf build", "cat <(rm -rf build)", "ls $(rm -rf build)",
            "sort --output=out.txt in.txt", "sort -o out.txt in.txt", "uniq in.txt out.txt",
            "sed -n '1w out.txt' in.txt", "sed -i '' 's/a/b/' f", "sed -n 'e rm x' f", "./ls", "PAGER=sh git log",
            "find . -fprint out.txt", "find . -delete", "fd -x rm", "fd --exec rm", "rg --pre sh foo",
            "tree -o out.txt", "file -C -m magic", "date 0101000026", "awk 'BEGIN { system (\"rm x\") }'",
            "env rm -rf build", "xargs rm", "ls; rm -rf build",
            // The tool gets the words after the shell removes quotes and backslashes, and an
            // expansion or glob can put a flag where the text shows none.
            "find . -type f '-delete'", "find . -type f \"-delete\"", "find . -type f -de\\lete",
            "find . $'-delete'", "find . -type f ${IFS}-delete", "find . -{delete,print}", "find . -type f -delet?",
            "fd '-x' rm", "sort '-o' out.txt in.txt", "git log '--output=log.txt'", "rg '--pre=sh' foo",
            "ls *(e:'touch x':)", "ls ${(e):-\\$\\(touch\\ x\\)}", "echo \"$(rm x)\"",
            "find . -type f -delete\u{0}x", "cat 'unterminated",
        ] {
            expectOptional(
                commandCodeAuto.evaluate(for: .command, toolCall: ["rawInput": ["command": .string(command)]], options: bothAllowOptions),
                nil,
                "commandcode .auto must ask before \(command)"
            )
        }
        // Everyday reads still pass without asking.
        for command in [
            "git log --oneline -5", "git --no-pager diff --stat", "git show HEAD:README.md", "git branch",
            "git branch --show-current", "git remote -v", "sed -n '10,40p' file.swift", "sed -n '$p' f",
            "rg foo Tivano", "cat a.txt | head -5", "find . -name '*.swift'", "date +%s", "ls -la && pwd",
            "rg 'foo|bar' Tivano", "grep -rn \"a; b\" docs", "git log --format='%h %s' -5", "sed -n \"10,40p\" f",
            "date '+%Y-%m-%d %H:%M'", "ls *.swift", "find . \\( -name '*.swift' -o -name '*.md' \\) -type f",
        ] {
            expectOptional(
                commandCodeAuto.evaluate(for: .command, toolCall: ["rawInput": ["command": .string(command)]], options: bothAllowOptions),
                "allow-once",
                "commandcode .auto read-only \(command) auto-selects allow_once"
            )
        }

        // (3) Empty or missing command asks.
        let emptyCommandCall: JSONValue = ["rawInput": ["command": ""]]
        let whitespaceCommandCall: JSONValue = ["rawInput": ["command": "   \n "]]
        let missingCommandCall: JSONValue = ["rawInput": [:]]
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: emptyCommandCall, options: bothAllowOptions),
            nil,
            "commandcode .auto empty command asks"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: whitespaceCommandCall, options: bothAllowOptions),
            nil,
            "commandcode .auto whitespace-only command asks"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: missingCommandCall, options: bothAllowOptions),
            nil,
            "commandcode .auto missing command key asks"
        )
        expectOptional(
            commandCodeAuto.evaluate(for: .command, toolCall: nil, options: bothAllowOptions),
            nil,
            "commandcode .auto nil toolCall asks"
        )

        // (4) Same read-only command on a provider without autoApprovesReadOnlyShell (e.g. .kimi) returns nil (asks).
        expectOptional(
            kimiAuto.evaluate(for: .command, toolCall: gitStatusCall, options: bothAllowOptions),
            nil,
            "kimi .auto read-only git status keeps pre-existing nil automaticOption"
        )
        expectOptional(
            kimiAuto.evaluate(for: .command, toolCall: lsCall, options: bothAllowOptions),
            nil,
            "kimi .auto read-only ls -la keeps pre-existing nil automaticOption"
        )
        expectOptional(
            kimiAuto.evaluate(for: .read, toolCall: inCwdCall, options: bothAllowOptions),
            nil,
            "kimi .auto read tool keeps pre-existing nil automaticOption"
        )

        print("PASS: ACP automaticOption, option validation, toolKind inference, and EphemeralAgentRunner approvalOptionID match permission contracts.")
    }
}
'''


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def source(path):
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def between(text, start, end, path):
    for marker in (start, end):
        count = text.count(marker)
        if count != 1:
            fail(f'{path.relative_to(ROOT)}: marker {marker!r} found {count} times, expected 1')
    start_index = text.index(start)
    end_index = text.index(end)
    if end_index <= start_index:
        fail(f'{path.relative_to(ROOT)}: marker {end!r} appears before {start!r}')
    return text[start_index:end_index]


def extract_block(text, marker, path):
    count = text.count(marker)
    if count != 1:
        fail(f'{path.relative_to(ROOT)}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    opening = text.find('{', start + len(marker))
    if opening < 0:
        fail(f'{path.relative_to(ROOT)}: no opening brace for {marker!r}')
    depth = 0
    in_string = False
    in_line_comment = False
    block_comment_depth = 0
    index = opening
    length = len(text)
    while index < length:
        ch = text[index]
        nxt = text[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == '/' and nxt == '*':
                block_comment_depth += 1
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment_depth -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string:
            if ch == '\\':
                index += 2
                continue
            if ch == '"':
                in_string = False
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment_depth = 1
            index += 2
            continue
        if ch == '"':
            in_string = True
            index += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    fail(f'{path.relative_to(ROOT)}: no closing brace for {marker!r}')


def require(snippet, tokens, label, path):
    for token in tokens:
        if token not in snippet:
            fail(f'{path.relative_to(ROOT)}: {label} is missing {token!r}')


def check_sources():
    acp = source(ACP)
    _ = source(ACP_CAPABILITIES)
    approval = source(READ_ONLY_APPROVAL)
    if 'enum ShellReadOnlyApproval' not in approval or 'static func allows(_ text: String) -> Bool' not in approval:
        fail(f'{READ_ONLY_APPROVAL.relative_to(ROOT)} must declare ShellReadOnlyApproval.allows(_:)')
    ephemeral = source(EPHEMERAL)

    handle_request_fn = extract_block(acp, HANDLE_REQUEST_MARKER, ACP)
    require(
        handle_request_fn,
        [
            'if !isPlan, !isQuestion, let optionID = automaticOption(for: call.kind, toolCall: toolCall, options: options)',
            'case "reject_once":',
            'case "reject_always":',
            'let mapped = otherOptions + rejectOnceOptions + rejectAlwaysOptions',
            'pendingPermissionOptions[key] = PendingPermissionOptions(',
        ],
        'handleRequest()',
        ACP,
    )

    resolve_approval_fn = extract_block(acp, RESOLVE_APPROVAL_MARKER, ACP)
    require(
        resolve_approval_fn,
        [
            'Self.permissionOutcome(for: optionID, advertised: advertised)',
            'pendingPermissionOptions.removeValue(forKey: requestID)',
        ],
        'resolveApproval()',
        ACP,
    )

    pending_options_struct = extract_block(acp, PENDING_OPTIONS_MARKER, ACP)
    is_decline_sentinel_fn = extract_block(acp, IS_DECLINE_SENTINEL_MARKER, ACP)
    permission_outcome_fn = extract_block(acp, PERMISSION_OUTCOME_MARKER, ACP)

    permission_path_keys = between(
        acp,
        'private static let permissionPathKeys = [',
        CANONICAL_PATH_MARKER,
        ACP,
    )
    canonical_path_fn = extract_block(acp, CANONICAL_PATH_MARKER, ACP)
    tool_call_paths_fn = extract_block(acp, TOOL_CALL_PATHS_MARKER, ACP)
    are_paths_allowed_fn = extract_block(acp, ARE_PATHS_ALLOWED_MARKER, ACP)

    automatic_option_fn = extract_block(acp, AUTOMATIC_OPTION_MARKER, ACP)
    require(
        automatic_option_fn,
        [
            'if configuration.deniesShell, kind == .command { return nil }',
            'case .fullAccess:',
            'case .autoAcceptEdits:',
            'case .auto where configuration.provider.acpCapabilities.autoApprovesReadOnlyShell:',
            'ShellReadOnlyApproval.allows(command)',
            '(kind == .edit || kind == .read || kind == .search) && areToolPathsAllowed(toolCall)',
            '$0["kind"]?.string == "allow_once"',
            '$0["kind"]?.string == "allow_always"',
        ],
        'automaticOption(for:toolCall:options:)',
        ACP,
    )

    clean_title_fn = extract_block(acp, CLEAN_TITLE_MARKER, ACP)
    inferred_kind_fn = extract_block(acp, INFERRED_KIND_MARKER, ACP)
    dsh_kind_fn = extract_block(acp, DSH_KIND_MARKER, ACP)
    require(
        inferred_kind_fn,
        [
            '"web_fetch"',
            '"web_search"',
            '"read_file"',
            '"grep_search"',
            '"write_file"',
        ],
        'inferredToolKind(_:)',
        ACP,
    )

    approval_option_fn = extract_block(ephemeral, APPROVAL_OPTION_MARKER, EPHEMERAL)
    require(
        approval_option_fn,
        [
            'case .fileChange:',
            'case .command, .tool, .permissions, .plan:',
            '$0.role == .approve',
            '$0.role == .approveAlways',
            '$0.role == .decline',
            '$0.role == .cancel',
        ],
        'approvalOptionID(for:)',
        EPHEMERAL,
    )

    return {
        '__PENDING_OPTIONS_STRUCT__': pending_options_struct,
        '__IS_DECLINE_SENTINEL_FN__': is_decline_sentinel_fn,
        '__PERMISSION_OUTCOME_FN__': permission_outcome_fn,
        '__PERMISSION_PATH_KEYS__': permission_path_keys,
        '__CANONICAL_PATH_FN__': canonical_path_fn,
        '__TOOL_CALL_PATHS_FN__': tool_call_paths_fn,
        '__ARE_PATHS_ALLOWED_FN__': are_paths_allowed_fn,
        '__AUTOMATIC_OPTION_FN__': automatic_option_fn,
        '__CLEAN_TITLE_FN__': clean_title_fn,
        '__INFERRED_KIND_FN__': inferred_kind_fn,
        '__DSH_KIND_FN__': dsh_kind_fn,
        '__APPROVAL_OPTION_ID_FN__': approval_option_fn,
    }


def check_behaviour(replacements):
    swift_source = SWIFT_TEMPLATE
    for placeholder, snippet in replacements.items():
        if placeholder not in swift_source:
            fail(f'SWIFT_TEMPLATE is missing {placeholder} placeholder')
        swift_source = swift_source.replace(placeholder, snippet)
    with tempfile.TemporaryDirectory(prefix='tivano-acp-permission-') as temp:
        directory = Path(temp)
        cache_dir = directory / 'cache'
        home_dir = directory / 'home'
        tmp_dir = directory / 'tmp'
        cache_dir.mkdir(parents=True, exist_ok=True)
        home_dir.mkdir(parents=True, exist_ok=True)
        tmp_dir.mkdir(parents=True, exist_ok=True)
        swift, binary = directory / 'Checks.swift', directory / 'checks'
        swift.write_text(swift_source, encoding='utf-8')
        env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(home_dir),
            'TMPDIR': str(tmp_dir) + '/',
            'CLANG_MODULE_CACHE_PATH': str(cache_dir),
            'LANG': 'en_US.UTF-8',
        }
        if 'DEVELOPER_DIR' in os.environ:
            env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        build = subprocess.run(
            [
                '/usr/bin/xcrun',
                'swiftc',
                '-swift-version',
                '5',
                '-parse-as-library',
                '-module-cache-path',
                str(cache_dir),
                str(ACP_CAPABILITIES),
                str(READ_ONLY_APPROVAL),
                str(swift),
                '-o',
                str(binary),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        if build.returncode != 0:
            fail(f'extracted ACP permission checks do not compile:\n{build.stderr.strip()}')
        run = subprocess.run([str(binary)], env=env, capture_output=True, text=True)
        if run.returncode != 0:
            fail(f'ACP permission checks failed:\n{(run.stderr or run.stdout).strip()}')
        print(run.stdout.strip())


def main():
    replacements = check_sources()
    check_behaviour(replacements)


if __name__ == '__main__':
    main()
