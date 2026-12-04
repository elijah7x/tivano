#!/usr/bin/env python3
"""Offline checks for in-memory MCPServerSnapshot and on-demand MCPProviderConfig formatting.

Compiles production `MCPProviderConfig.swift`, `MCPServerSnapshot.swift`, and `JSONValue.swift`
together with `MCPResolvedServer` (extracted verbatim from `Tivano/Core/Models/MCP.swift`) and
`MCPPaths.writePrivate` (extracted verbatim from `Tivano/Services/MCP/MCPPaths.swift`) against
minimal fail-closed temp-directory stubs (`MCPStore.waitUntilReady`, `MCPPaths`, and
`LoginEnvironment`).

Verifies:
1. `writeAll` + `publish` of a local server with `env` and a remote server with `headers` writes
   `claude.json` at `0600` in Claude's format and removes pre-seeded `codex.json` and `copilot.json`.
2. Overwriting `claude.json` (and seeding bogus `codex.json` / `copilot.json`) after publishing
   does not affect `acpServers` (`allowsHTTP` true and false), `codexOverrides`,
   `copilotArguments` (plus its session file), or `opencodeEnvironment`:
   every consumer reflects only the published in-memory snapshot.
3. An empty publish removes `claude.json` and yields `acpServers` `[]`, `codexOverrides` `nil`,
   `copilotArguments` `[]`, `opencodeEnvironment` `[:]`, and `claudeConfigPath` `nil`; published
   servers with `claude.json` missing also yield `claudeConfigPath` `nil`.
4. `acpServers` shape: sorted by server id; with `allowsHTTP`, an `http` object with sorted
   header entries; without `allowsHTTP`, `mcp-remote` via an executable fake `npx` on the temp
   `PATH` with `MCP_HEADER_i` env entries; an executable absolute fixture command resolves while
   an unresolvable command lands in `skipped`.
5. Structural invariants: `PersistenceQueue.export` calls `MCPProviderConfig.writeAll(servers)`
   before `MCPServerSnapshot.publish(servers)`; no Swift file under `Tivano/` mentions
   `codex.json` or `copilot.json` except the obsolete-file removal in `writeAll`; nothing calls
   `Data(contentsOf: MCPPaths.claudeConfigURL)`; `MCPHub` reads `MCPServerSnapshot.current`
   without awaiting `ready()` or `waitUntilReady()`; and provider session launch paths await
   readiness.

Never touches networks, Keychain, real HOME, or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
MCP_MODEL = ROOT / 'Tivano/Core/Models/MCP.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
MCP_SNAPSHOT = ROOT / 'Tivano/Services/MCP/MCPServerSnapshot.swift'
MCP_PATHS = ROOT / 'Tivano/Services/MCP/MCPPaths.swift'
MCP_CONFIG = ROOT / 'Tivano/Services/MCP/MCPProviderConfig.swift'
MCP_STORE = ROOT / 'Tivano/Services/MCP/MCPStore.swift'
MCP_HUB = ROOT / 'Tivano/Services/MCP/MCPHub.swift'
ACP_SESSION = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'
CODEX_SESSION = ROOT / 'Tivano/Services/Providers/CodexSession.swift'
PI_RPC_SESSION = ROOT / 'Tivano/Services/Providers/PiRPCSession.swift'
PI_SESSION = ROOT / 'Tivano/Services/Providers/PiSession.swift'
OMP_SESSION = ROOT / 'Tivano/Services/Providers/OmpSession.swift'

RESOLVED_SERVER_MARKER = 'struct MCPResolvedServer: Sendable, Hashable, Identifiable'
WRITE_PRIVATE_MARKER = 'static func writePrivate(_ data: Data, to url: URL) -> Bool'

SHIMS_TEMPLATE = r'''import Foundation

enum CheckRoot {
    static let url: URL = {
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_MCP_CHECK_ROOT"],
              raw.hasPrefix("/") else {
            preconditionFailure("TIVANO_MCP_CHECK_ROOT must be an absolute path")
        }
        return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
    }()

    static func requireConfined(_ target: URL) {
        let path = target.standardizedFileURL.path
        let root = url.path
        precondition(path == root || path.hasPrefix(root + "/"), "Path escaped temp root: \(path)")
    }
}

enum MCPStore {
    static func waitUntilReady() async {}
}

enum MCPPaths {
    static let directory: URL = {
        let dir = CheckRoot.url.appendingPathComponent("mcp", isDirectory: true)
        CheckRoot.requireConfined(dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }()

    static let claudeConfigURL = directory.appendingPathComponent("claude.json")

    @discardableResult
    __WRITE_PRIVATE_FN__
}

enum LoginEnvironment {
    static var homeDirectory: String {
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_MCP_CHECK_HOME"],
              raw.hasPrefix("/") else {
            preconditionFailure("TIVANO_MCP_CHECK_HOME must be an absolute path")
        }
        let url = URL(fileURLWithPath: raw, isDirectory: true)
        CheckRoot.requireConfined(url)
        return url.standardizedFileURL.path
    }

    static func which(_ name: String) -> URL? {
        guard !name.isEmpty else { return nil }
        let fm = FileManager.default
        if name.contains("/") {
            let url = URL(fileURLWithPath: name)
            CheckRoot.requireConfined(url)
            return fm.isExecutableFile(atPath: url.path) ? url : nil
        }
        guard let rawPath = ProcessInfo.processInfo.environment["TIVANO_MCP_CHECK_PATH"],
              !rawPath.isEmpty else {
            return nil
        }
        for entry in rawPath.split(separator: ":") {
            let dir = URL(fileURLWithPath: String(entry), isDirectory: true).standardizedFileURL
            CheckRoot.requireConfined(dir)
            let candidate = dir.appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}
'''

MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw CheckFailure(message)
    }
}

func posixMode(of url: URL) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let number = attrs[.posixPermissions] as? NSNumber else {
        throw CheckFailure("Missing posixPermissions on \(url.path)")
    }
    return number.intValue & 0o777
}

func makeExecutable(at url: URL) throws {
    CheckRoot.requireConfined(url)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
}

@main
struct MCPConfigChecks {
    static func main() async {
        do {
            try await runChecks()
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func runChecks() async throws {
        let fm = FileManager.default
        let root = CheckRoot.url
        let home = URL(fileURLWithPath: LoginEnvironment.homeDirectory, isDirectory: true)
        let mcpDir = MCPPaths.directory
        let claudeURL = MCPPaths.claudeConfigURL
        let codexURL = mcpDir.appendingPathComponent("codex.json")
        let copilotURL = mcpDir.appendingPathComponent("copilot.json")

        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let toolsDir = root.appendingPathComponent("tools", isDirectory: true)
        let fakeNpxURL = binDir.appendingPathComponent("npx")
        let localToolURL = toolsDir.appendingPathComponent("fixture-mcp-server")
        try makeExecutable(at: fakeNpxURL)
        try makeExecutable(at: localToolURL)

        // Seed user config files inside the confined temp home directory.
        let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
        try fm.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try Data("[mcp_servers.user-codex]\ncommand = \"echo\"\n[mcp_servers.github]\ncommand = \"echo\"\n".utf8)
            .write(to: codexHome.appendingPathComponent("config.toml"), options: .atomic)

        let copilotHome = home.appendingPathComponent(".copilot", isDirectory: true)
        try fm.createDirectory(at: copilotHome, withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"github":{"command":"echo"},"user-copilot":{"command":"echo"}}}"#.utf8)
            .write(to: copilotHome.appendingPathComponent("mcp-config.json"), options: .atomic)

        // Pre-seed obsolete codex.json and copilot.json plus a stray claude.json before first publish.
        let preSeedClaude: JSONValue = .object([
            "mcpServers": .object([
                "preseed-only": .object(["command": .string(localToolURL.path), "args": .array([])]),
            ]),
        ])
        MCPPaths.writePrivate(preSeedClaude.data(pretty: true), to: claudeURL)
        MCPPaths.writePrivate(Data("{\"mcp_servers\":{\"stale\":{}}}".utf8), to: codexURL)
        MCPPaths.writePrivate(Data("{\"mcpServers\":{\"stale\":{}}}".utf8), to: copilotURL)

        // Fail-closed before first publish: even with files on disk, consumers see no servers.
        try expect(MCPServerSnapshot.current.isEmpty, "pre-publish current must be []")
        let preReady = await MCPServerSnapshot.ready()
        try expect(preReady.isEmpty, "pre-publish ready() must be []")
        let preACP = await MCPProviderConfig.acpServers(allowsHTTP: true)
        try expect(preACP.servers == .array([]) && preACP.skipped.isEmpty, "pre-publish acpServers must be empty")
        try expect(MCPProviderConfig.codexOverrides() == nil, "pre-publish codexOverrides must be nil")
        try expect(MCPProviderConfig.claudeConfigPath() == nil, "pre-publish claudeConfigPath must be nil even if claude.json exists")
        try expect(MCPProviderConfig.copilotArguments().isEmpty, "pre-publish copilotArguments must be []")
        try expect(MCPProviderConfig.opencodeEnvironment().isEmpty, "pre-publish opencodeEnvironment must be [:]")

        // (1) writeAll + publish writes claude.json at 0600 in Claude format and removes codex.json & copilot.json.
        let localServer = MCPResolvedServer(
            id: "github",
            name: "GitHub",
            command: localToolURL.path,
            args: ["--stdio", "v1"],
            env: ["Z_TOKEN": "z-val", "A_KEY": "a-val"],
            url: nil,
            headers: [:],
            oauthUpstream: nil
        )
        let remoteServer = MCPResolvedServer(
            id: "remote-docs",
            name: "Remote Docs",
            command: nil,
            args: [],
            env: [:],
            url: "https://docs.example.invalid/mcp",
            headers: ["X-Zebra": "zebra-val", "Authorization": "Bearer tok-123"],
            oauthUpstream: nil
        )
        let published = [localServer, remoteServer]
        MCPProviderConfig.writeAll(published)
        MCPServerSnapshot.publish(published)

        try expect(fm.fileExists(atPath: claudeURL.path), "(1) writeAll must write claude.json")
        try expect(!fm.fileExists(atPath: codexURL.path), "(1) writeAll must remove pre-seeded codex.json")
        try expect(!fm.fileExists(atPath: copilotURL.path), "(1) writeAll must remove pre-seeded copilot.json")
        try expect(try posixMode(of: claudeURL) == 0o600, "(1) claude.json must have mode 0600")

        let expectedClaude: JSONValue = .object([
            "mcpServers": .object([
                "github": .object([
                    "command": .string(localToolURL.path),
                    "args": .array([.string("--stdio"), .string("v1")]),
                    "env": .object(["A_KEY": .string("a-val"), "Z_TOKEN": .string("z-val")]),
                ]),
                "remote-docs": .object([
                    "type": .string("http"),
                    "url": .string("https://docs.example.invalid/mcp"),
                    "headers": .object([
                        "Authorization": .string("Bearer tok-123"),
                        "X-Zebra": .string("zebra-val"),
                    ]),
                ]),
            ]),
        ])
        let claudeDiskData = try Data(contentsOf: claudeURL)
        try expect(JSONValue.parse(claudeDiskData) == expectedClaude, "(1) claude.json content mismatch")
        try expect(MCPProviderConfig.claudeConfigPath() == claudeURL.path, "(1) claudeConfigPath must return claude.json path")

        // (2) Overwrite claude.json (and plant bogus codex.json / copilot.json): all consumers keep published servers.
        let bogusClaude: JSONValue = .object([
            "mcpServers": .object([
                "bogus-local": .object([
                    "command": .string(localToolURL.path),
                    "args": .array([.string("--bogus")]),
                ]),
                "bogus-remote": .object([
                    "type": .string("http"),
                    "url": .string("https://bogus.example.invalid/mcp"),
                ]),
            ]),
        ])
        MCPPaths.writePrivate(bogusClaude.data(pretty: true), to: claudeURL)
        MCPPaths.writePrivate(Data(#"{"mcp_servers":{"bogus-codex":{"command":"echo"}}}"#.utf8), to: codexURL)
        MCPPaths.writePrivate(Data(#"{"mcpServers":{"bogus-copilot":{"type":"local","command":"echo","args":[],"env":{},"tools":["*"]}}}"#.utf8), to: copilotURL)

        let expectedACPHTTP: JSONValue = .array([
            .object([
                "name": .string("github"),
                "command": .string(localToolURL.path),
                "args": .array([.string("--stdio"), .string("v1")]),
                "env": .array([
                    .object(["name": .string("A_KEY"), "value": .string("a-val")]),
                    .object(["name": .string("Z_TOKEN"), "value": .string("z-val")]),
                ]),
            ]),
            .object([
                "type": .string("http"),
                "name": .string("remote-docs"),
                "url": .string("https://docs.example.invalid/mcp"),
                "headers": .array([
                    .object(["name": .string("Authorization"), "value": .string("Bearer tok-123")]),
                    .object(["name": .string("X-Zebra"), "value": .string("zebra-val")]),
                ]),
            ]),
        ])
        let acpHTTP = await MCPProviderConfig.acpServers(allowsHTTP: true)
        try expect(acpHTTP.skipped.isEmpty, "(2) acpServers(allowsHTTP: true) unexpected skipped: \(acpHTTP.skipped)")
        try expect(acpHTTP.servers == expectedACPHTTP, "(2) acpServers(allowsHTTP: true) read bogus file or mismatched: \(acpHTTP.servers.compactString)")

        let expectedACPStdio: JSONValue = .array([
            .object([
                "name": .string("github"),
                "command": .string(localToolURL.path),
                "args": .array([.string("--stdio"), .string("v1")]),
                "env": .array([
                    .object(["name": .string("A_KEY"), "value": .string("a-val")]),
                    .object(["name": .string("Z_TOKEN"), "value": .string("z-val")]),
                ]),
            ]),
            .object([
                "name": .string("remote-docs"),
                "command": .string(fakeNpxURL.path),
                "args": .array([
                    .string("-y"),
                    .string("mcp-remote"),
                    .string("https://docs.example.invalid/mcp"),
                    .string("--header"),
                    .string("Authorization: ${MCP_HEADER_0}"),
                    .string("--header"),
                    .string("X-Zebra: ${MCP_HEADER_1}"),
                ]),
                "env": .array([
                    .object(["name": .string("MCP_HEADER_0"), "value": .string("Bearer tok-123")]),
                    .object(["name": .string("MCP_HEADER_1"), "value": .string("zebra-val")]),
                ]),
            ]),
        ])
        let acpStdio = await MCPProviderConfig.acpServers(allowsHTTP: false)
        try expect(acpStdio.skipped.isEmpty, "(2) acpServers(allowsHTTP: false) unexpected skipped: \(acpStdio.skipped)")
        try expect(acpStdio.servers == expectedACPStdio, "(2) acpServers(allowsHTTP: false) read bogus file or mismatched: \(acpStdio.servers.compactString)")

        let expectedCodexOverrides: JSONValue = .object([
            "github": .object([
                "command": .string(localToolURL.path),
                "args": .array([.string("--stdio"), .string("v1")]),
                "env": .object(["A_KEY": .string("a-val"), "Z_TOKEN": .string("z-val")]),
            ]),
            "remote-docs": .object([
                "url": .string("https://docs.example.invalid/mcp"),
                "http_headers": .object([
                    "Authorization": .string("Bearer tok-123"),
                    "X-Zebra": .string("zebra-val"),
                ]),
            ]),
            "user-codex": .object(["enabled": .bool(false)]),
        ])
        let codexOverrides = MCPProviderConfig.codexOverrides()
        try expect(codexOverrides == expectedCodexOverrides, "(2) codexOverrides mismatch: \(String(describing: codexOverrides?.compactString))")

        let expectedCopilot: JSONValue = .object([
            "mcpServers": .object([
                "github": .object([
                    "type": .string("local"),
                    "command": .string(localToolURL.path),
                    "args": .array([.string("--stdio"), .string("v1")]),
                    "env": .object(["A_KEY": .string("a-val"), "Z_TOKEN": .string("z-val")]),
                    "tools": .array([.string("*")]),
                ]),
                "remote-docs": .object([
                    "type": .string("http"),
                    "url": .string("https://docs.example.invalid/mcp"),
                    "headers": .object([
                        "Authorization": .string("Bearer tok-123"),
                        "X-Zebra": .string("zebra-val"),
                    ]),
                    "tools": .array([.string("*")]),
                ]),
            ]),
        ])
        let copilotArgs = MCPProviderConfig.copilotArguments()
        try expect(
            copilotArgs.count == 5
                && copilotArgs[0] == "--additional-mcp-config"
                && copilotArgs[1].hasPrefix("@")
                && copilotArgs[2] == "--disable-mcp-server"
                && copilotArgs[3] == "user-copilot"
                && copilotArgs[4] == "--disable-builtin-mcps",
            "(2) copilotArguments mismatch: \(copilotArgs)"
        )
        let sessionFileURL = URL(fileURLWithPath: String(copilotArgs[1].dropFirst()))
        try expect(try posixMode(of: sessionFileURL) == 0o600, "(2) copilot session file must be 0600")
        let sessionFileData = try Data(contentsOf: sessionFileURL)
        try expect(JSONValue.parse(sessionFileData) == expectedCopilot, "(2) copilot session file content mismatch")

        let opencodeEnv = MCPProviderConfig.opencodeEnvironment()
        guard let opencodeContent = opencodeEnv["OPENCODE_CONFIG_CONTENT"], opencodeEnv.count == 1 else {
            throw CheckFailure("(2) opencodeEnvironment missing OPENCODE_CONFIG_CONTENT: \(opencodeEnv)")
        }
        try expect(!opencodeContent.contains("bogus"), "(2) opencodeEnvironment leaked bogus disk server")
        let expectedOpencode: JSONValue = .object([
            "$schema": .string("https://opencode.ai/config.json"),
            "mcp": .object([
                "github": .object([
                    "type": .string("local"),
                    "command": .array([.string(localToolURL.path), .string("--stdio"), .string("v1")]),
                    "enabled": .bool(true),
                    "environment": .object(["A_KEY": .string("a-val"), "Z_TOKEN": .string("z-val")]),
                ]),
                "remote-docs": .object([
                    "type": .string("remote"),
                    "url": .string("https://docs.example.invalid/mcp"),
                    "enabled": .bool(true),
                    "headers": .object([
                        "Authorization": .string("Bearer tok-123"),
                        "X-Zebra": .string("zebra-val"),
                    ]),
                ]),
            ]),
        ])
        try expect(JSONValue.parse(opencodeContent) == expectedOpencode, "(2) opencodeEnvironment JSON mismatch: \(opencodeContent)")

        // (3) Published servers with missing claude.json -> claudeConfigPath nil;
        //     empty writeAll + publish removes claude.json and empties all consumers.
        try fm.removeItem(at: claudeURL)
        try expect(MCPProviderConfig.claudeConfigPath() == nil, "(3) claudeConfigPath must be nil when claude.json is missing")

        MCPPaths.writePrivate(expectedClaude.data(pretty: true), to: claudeURL)
        try expect(MCPProviderConfig.claudeConfigPath() == claudeURL.path, "(3) claudeConfigPath must return path once claude.json is restored")

        MCPProviderConfig.writeAll([])
        MCPServerSnapshot.publish([])

        try expect(!fm.fileExists(atPath: claudeURL.path), "(3) empty writeAll must remove claude.json")
        try expect(!fm.fileExists(atPath: codexURL.path), "(3) empty writeAll must remove codex.json")
        try expect(!fm.fileExists(atPath: copilotURL.path), "(3) empty writeAll must remove copilot.json")
        let emptyACPHTTP = await MCPProviderConfig.acpServers(allowsHTTP: true)
        let emptyACPStdio = await MCPProviderConfig.acpServers(allowsHTTP: false)
        try expect(emptyACPHTTP.servers == .array([]) && emptyACPHTTP.skipped.isEmpty, "(3) empty acpServers(true) must be ([], [])")
        try expect(emptyACPStdio.servers == .array([]) && emptyACPStdio.skipped.isEmpty, "(3) empty acpServers(false) must be ([], [])")
        try expect(MCPProviderConfig.codexOverrides() == nil, "(3) empty codexOverrides must be nil")
        try expect(MCPProviderConfig.copilotArguments().isEmpty, "(3) empty copilotArguments must be []")
        try expect(MCPProviderConfig.opencodeEnvironment().isEmpty, "(3) empty opencodeEnvironment must be [:]")
        try expect(MCPProviderConfig.claudeConfigPath() == nil, "(3) empty claudeConfigPath must be nil")

        // Even if a stray claude.json exists while snapshot is empty, claudeConfigPath stays nil.
        MCPPaths.writePrivate(expectedClaude.data(pretty: true), to: claudeURL)
        try expect(MCPProviderConfig.claudeConfigPath() == nil, "(3) empty snapshot with stray claude.json must still return nil")
        try fm.removeItem(at: claudeURL)

        // (4) acpServers sorting, HTTP headers, mcp-remote fallback, executable local command, and skipped command.
        let zRemote = MCPResolvedServer(
            id: "z-remote",
            name: "Z Remote",
            command: nil,
            args: [],
            env: [:],
            url: "https://api.example.invalid/mcp",
            headers: [
                "X-Second": "two",
                "Accept": "application/json",
                "Authorization": "Bearer secret-one",
            ],
            oauthUpstream: nil
        )
        let mUnresolvable = MCPResolvedServer(
            id: "m-missing",
            name: "Missing Tool",
            command: "unresolvable-fixture-command",
            args: ["--serve"],
            env: ["K": "V"],
            url: nil,
            headers: [:],
            oauthUpstream: nil
        )
        let aExec = MCPResolvedServer(
            id: "a-local",
            name: "Local Tool",
            command: localToolURL.path,
            args: ["serve", "--quiet"],
            env: ["Z_ENV": "2", "B_ENV": "1"],
            url: nil,
            headers: [:],
            oauthUpstream: nil
        )
        MCPServerSnapshot.publish([zRemote, mUnresolvable, aExec])

        let shapeHTTP = await MCPProviderConfig.acpServers(allowsHTTP: true)
        try expect(shapeHTTP.skipped == ["m-missing"], "(4) allowsHTTP=true skipped mismatch: \(shapeHTTP.skipped)")
        let expectedShapeHTTP: JSONValue = .array([
            .object([
                "name": .string("a-local"),
                "command": .string(localToolURL.path),
                "args": .array([.string("serve"), .string("--quiet")]),
                "env": .array([
                    .object(["name": .string("B_ENV"), "value": .string("1")]),
                    .object(["name": .string("Z_ENV"), "value": .string("2")]),
                ]),
            ]),
            .object([
                "type": .string("http"),
                "name": .string("z-remote"),
                "url": .string("https://api.example.invalid/mcp"),
                "headers": .array([
                    .object(["name": .string("Accept"), "value": .string("application/json")]),
                    .object(["name": .string("Authorization"), "value": .string("Bearer secret-one")]),
                    .object(["name": .string("X-Second"), "value": .string("two")]),
                ]),
            ]),
        ])
        try expect(shapeHTTP.servers == expectedShapeHTTP, "(4) allowsHTTP=true shape mismatch: \(shapeHTTP.servers.compactString)")

        let directHTTP = MCPProviderConfig.acpServers([zRemote, mUnresolvable, aExec], allowsHTTP: true)
        try expect(directHTTP.servers == expectedShapeHTTP && directHTTP.skipped == ["m-missing"], "(4) pure acpServers(_:allowsHTTP:) mismatch")

        let shapeStdio = await MCPProviderConfig.acpServers(allowsHTTP: false)
        try expect(shapeStdio.skipped == ["m-missing"], "(4) allowsHTTP=false skipped mismatch: \(shapeStdio.skipped)")
        let expectedShapeStdio: JSONValue = .array([
            .object([
                "name": .string("a-local"),
                "command": .string(localToolURL.path),
                "args": .array([.string("serve"), .string("--quiet")]),
                "env": .array([
                    .object(["name": .string("B_ENV"), "value": .string("1")]),
                    .object(["name": .string("Z_ENV"), "value": .string("2")]),
                ]),
            ]),
            .object([
                "name": .string("z-remote"),
                "command": .string(fakeNpxURL.path),
                "args": .array([
                    .string("-y"),
                    .string("mcp-remote"),
                    .string("https://api.example.invalid/mcp"),
                    .string("--header"),
                    .string("Accept: ${MCP_HEADER_0}"),
                    .string("--header"),
                    .string("Authorization: ${MCP_HEADER_1}"),
                    .string("--header"),
                    .string("X-Second: ${MCP_HEADER_2}"),
                ]),
                "env": .array([
                    .object(["name": .string("MCP_HEADER_0"), "value": .string("application/json")]),
                    .object(["name": .string("MCP_HEADER_1"), "value": .string("Bearer secret-one")]),
                    .object(["name": .string("MCP_HEADER_2"), "value": .string("two")]),
                ]),
            ]),
        ])
        try expect(shapeStdio.servers == expectedShapeStdio, "(4) allowsHTTP=false shape mismatch: \(shapeStdio.servers.compactString)")
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def extract_block(text: str, marker: str, path: Path) -> str:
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
    return ''


def require_ordered(block: str, first: str, second: str, label: str) -> None:
    if first not in block:
        fail(f'{label}: missing marker {first!r}')
    if second not in block:
        fail(f'{label}: missing marker {second!r}')
    if block.index(first) >= block.index(second):
        fail(f'{label}: {first!r} must come before {second!r}')


def check_structural() -> tuple[str, str]:
    mcp_model_text = read_source(MCP_MODEL)
    mcp_paths_text = read_source(MCP_PATHS)
    mcp_config_text = read_source(MCP_CONFIG)
    mcp_store_text = read_source(MCP_STORE)
    mcp_hub_text = read_source(MCP_HUB)

    resolved_server_decl = extract_block(mcp_model_text, RESOLVED_SERVER_MARKER, MCP_MODEL)
    write_private_decl = extract_block(mcp_paths_text, WRITE_PRIVATE_MARKER, MCP_PATHS)

    if 'static let claudeConfigURL = directory.appendingPathComponent("claude.json")' not in mcp_paths_text:
        fail('Tivano/Services/MCP/MCPPaths.swift: missing claudeConfigURL declaration')

    export_block = extract_block(
        mcp_store_text,
        'func export(_ targets: [ExportTarget],',
        MCP_STORE,
    )
    require_ordered(
        export_block,
        'MCPProviderConfig.writeAll(servers)',
        'MCPServerSnapshot.publish(servers)',
        'MCPStore.PersistenceQueue.export',
    )

    write_all_block = extract_block(
        mcp_config_text,
        'static func writeAll(_ servers: [MCPResolvedServer])',
        MCP_CONFIG,
    )
    for obsolete in ('"codex.json"', '"copilot.json"'):
        if obsolete not in write_all_block:
            fail(f'MCPProviderConfig.writeAll must remove obsolete {obsolete}')

    swift_files = sorted((ROOT / 'Tivano').rglob('*.swift'))
    if not swift_files:
        fail('no Swift files found under Tivano/')

    failures: list[str] = []
    for path in swift_files:
        text = path.read_text(encoding='utf-8')
        rel = path.relative_to(ROOT)
        scanned = text
        if path == MCP_CONFIG:
            scanned = text.replace(write_all_block, '', 1)
        for token in ('codex.json', 'copilot.json', 'codexConfigURL', 'copilotConfigURL'):
            if token in scanned:
                failures.append(f'{rel}: unexpected reference to {token!r}')
        if 'Data(contentsOf: MCPPaths.claudeConfigURL)' in text:
            failures.append(f'{rel}: unexpected Data(contentsOf: MCPPaths.claudeConfigURL)')

    read_specs_block = extract_block(
        mcp_hub_text,
        'nonisolated private static func readSpecs() -> [String: MCPServerSpec]',
        MCP_HUB,
    )
    if 'MCPServerSnapshot.current' not in read_specs_block:
        failures.append('MCPHub.readSpecs() must read MCPServerSnapshot.current')
    for forbidden in ('MCPServerSnapshot.ready(', 'MCPStore.waitUntilReady('):
        if forbidden in mcp_hub_text:
            failures.append(f'MCPHub.swift must never call {forbidden}')

    acp_open = extract_block(
        read_source(ACP_SESSION),
        'func openSession(_ connection: JSONRPCConnection) async throws -> JSONValue',
        ACP_SESSION,
    )
    if 'let (servers, skipped) = await MCPProviderConfig.acpServers(allowsHTTP: supportsHTTPMCP)' not in acp_open:
        failures.append('ACPSession.openSession must await MCPProviderConfig.acpServers(allowsHTTP: supportsHTTPMCP)')

    claude_read = extract_block(
        read_source(CLAUDE_SESSION),
        'private nonisolated static func readClaudeMCPConfigPath() async -> String?',
        CLAUDE_SESSION,
    )
    require_ordered(
        claude_read,
        'await MCPStore.waitUntilReady()',
        'MCPProviderConfig.claudeConfigPath()',
        'ClaudeSession.readClaudeMCPConfigPath()',
    )

    codex_start = extract_block(
        read_source(CODEX_SESSION),
        'func start() async throws -> String',
        CODEX_SESSION,
    )
    require_ordered(
        codex_start,
        'await MCPStore.waitUntilReady()',
        'threadParameters',
        'CodexSession.start()',
    )

    pi_rpc_start = extract_block(
        read_source(PI_RPC_SESSION),
        'func start() async throws -> String',
        PI_RPC_SESSION,
    )
    require_ordered(
        pi_rpc_start,
        'await MCPStore.waitUntilReady()',
        'launch = try prepareLaunch()',
        'PiRPCSession.start()',
    )

    for session_path, label in ((PI_SESSION, 'PiSession'), (OMP_SESSION, 'OmpSession')):
        prepare_block = extract_block(
            read_source(session_path),
            'override func prepareLaunch() throws -> (arguments: [String], environment: [String: String])',
            session_path,
        )
        if 'if let path = MCPProviderConfig.claudeConfigPath()' not in prepare_block:
            failures.append(f'{label}.prepareLaunch() must use `if let path = MCPProviderConfig.claudeConfigPath()`')
        if 'MCPPaths.claudeConfigURL' in prepare_block:
            failures.append(f'{label}.prepareLaunch() must not read MCPPaths.claudeConfigURL directly')

    if failures:
        fail('\n'.join(failures))

    return resolved_server_decl, write_private_decl


def run_swift_harness(resolved_server_decl: str, write_private_decl: str) -> None:
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    for path in (JSON_VALUE, MCP_SNAPSHOT, MCP_CONFIG):
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-mcp-config-checks-') as temp:
        directory = Path(temp).resolve()
        extracted_path = directory / 'ExtractedModels.swift'
        shims_path = directory / 'Shims.swift'
        main_path = directory / 'Main.swift'
        binary = directory / 'mcp-config-checks'

        extracted_path.write_text('import Foundation\n\n' + resolved_server_decl + '\n', encoding='utf-8')
        shims_source = SHIMS_TEMPLATE.replace('__WRITE_PRIVATE_FN__', write_private_decl)
        if '__WRITE_PRIVATE_FN__' in shims_source:
            fail('failed to inject MCPPaths.writePrivate into Shims.swift')
        shims_path.write_text(shims_source, encoding='utf-8')
        main_path.write_text(MAIN_SWIFT, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(directory / 'cache'),
        }
        if 'DEVELOPER_DIR' in os.environ:
            compile_env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        compile_cmd = [
            compiler,
            '-swift-version', '6',
            '-enable-upcoming-feature', 'InferIsolatedConformances',
            '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
            '-parse-as-library',
            '-target', f'{platform.machine()}-apple-macos15.0',
            '-sdk', sdk,
            '-j', '4',
            '-module-cache-path', str(directory / 'cache'),
            str(JSON_VALUE),
            str(extracted_path),
            str(MCP_SNAPSHOT),
            str(MCP_CONFIG),
            str(shims_path),
            str(main_path),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        run_root = directory / 'run'
        run_home = run_root / 'home'
        run_bin = run_root / 'bin'
        run_home.mkdir(parents=True, mode=0o700)
        run_bin.mkdir(parents=True, mode=0o700)

        run_env = {
            'PATH': str(run_bin),
            'HOME': str(run_home),
            'CFFIXED_USER_HOME': str(run_home),
            'TMPDIR': str(run_root) + '/',
            'TIVANO_MCP_CHECK_ROOT': str(run_root),
            'TIVANO_MCP_CHECK_HOME': str(run_home),
            'TIVANO_MCP_CHECK_PATH': str(run_bin),
        }
        ran = subprocess.run([str(binary)], cwd=run_root, env=run_env, capture_output=True, text=True, timeout=60)
        if ran.returncode != 0:
            detail = (ran.stderr or ran.stdout).strip()
            fail(f'mcp-config-checks exited {ran.returncode}:\n{detail[-4000:]}')

        # Cross-check from Python that the run left no codex.json, copilot.json, or claude.json behind after case (3)/(4).
        mcp_dir = run_root / 'mcp'
        for name in ('codex.json', 'copilot.json', 'claude.json'):
            if (mcp_dir / name).exists():
                fail(f'unexpected leftover {name} in {mcp_dir}')
        session_files = sorted(mcp_dir.glob('copilot-session-*.json'))
        if len(session_files) != 1:
            fail(f'expected 1 per-process copilot session file, found {session_files!r}')
        mode = stat.S_IMODE(session_files[0].stat().st_mode)
        if mode != 0o600:
            fail(f'copilot session file mode is {oct(mode)}, expected 0o600')


def main() -> int:
    if sys.flags.optimize:
        fail('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')
    resolved_server_decl, write_private_decl = check_structural()
    run_swift_harness(resolved_server_decl, write_private_decl)
    print(
        'PASS: MCPServerSnapshot and MCPProviderConfig format all provider configs from memory, '
        'keep only claude.json (0600) on disk, clean up obsolete files, and preserve ACP/Codex/Copilot/OpenCode shapes.'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

# NEGATIVE-CONTROL:
# - In Tivano/Services/MCP/MCPProviderConfig.swift (`acpServers(_:allowsHTTP:)`), replace
#   `for server in servers.sorted(by: { $0.id < $1.id })` with reading `Data(contentsOf: MCPPaths.claudeConfigURL)`:
#   breaks Structural (5) (`unexpected Data(contentsOf: MCPPaths.claudeConfigURL)`) and Runtime (2)
#   (`acpServers` returns `bogus-local` / `bogus-remote` instead of the published snapshot).
# - In Tivano/Services/MCP/MCPProviderConfig.swift (`opencodeEnvironment()`), replace
#   `let current = MCPServerSnapshot.current` with reading `MCPPaths.claudeConfigURL`:
#   breaks Structural (5) and Runtime (2) (`opencodeEnvironment leaked bogus disk server`).
# - In Tivano/Services/MCP/MCPProviderConfig.swift (`codexOverrides()` or `copilotArguments()`), read
#   `MCPPaths.directory.appendingPathComponent("codex.json")` or `"copilot.json"` from disk:
#   breaks Structural (5) (`unexpected reference to 'codex.json'` / `'copilot.json'`) and Runtime (2)
#   (`codexOverrides` / the copilot session file returns `bogus-codex` / `bogus-copilot`).
# - In Tivano/Services/MCP/MCPProviderConfig.swift (`claudeConfigPath()`), drop `!MCPServerSnapshot.current.isEmpty`:
#   breaks Fail-closed pre-publish check and Runtime (3) (`empty snapshot with stray claude.json must still return nil`).
# - In Tivano/Services/MCP/MCPProviderConfig.swift (`claudeConfigPath()`), drop `FileManager.default.fileExists(atPath: path)`:
#   breaks Runtime (3) (`claudeConfigPath must be nil when claude.json is missing`).
# - In Tivano/Services/MCP/MCPProviderConfig.swift (`writeAll(_:)`), remove the `"codex.json"` or `"copilot.json"` unlink:
#   breaks Structural (5) (`MCPProviderConfig.writeAll must remove obsolete ...`) and Runtime (1) / (3).
# - In Tivano/Services/MCP/MCPStore.swift (`PersistenceQueue.export`), swap `MCPServerSnapshot.publish(servers)`
#   above `MCPProviderConfig.writeAll(servers)`:
#   breaks Structural (5) (`'MCPProviderConfig.writeAll(servers)' must come before 'MCPServerSnapshot.publish(servers)'`).
# - In Tivano/Services/MCP/MCPHub.swift (`readSpecs()`), call `MCPServerSnapshot.ready()` or `MCPStore.waitUntilReady()`:
#   breaks Structural (5) (`MCPHub.swift must never call ...`).
