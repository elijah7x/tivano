#!/usr/bin/env python3
"""Offline checks for CodeHost metadata, host normalization, CLI status parsers, assets, and settings wiring.

Compiles Tivano/Core/Models/CodeHost.swift and Tivano/Core/Support/Text.swift with an inline
Swift harness in a temporary directory via swiftc, and verifies required icons and source markers
without touching network, Keychain, or real user CLIs.
"""
from __future__ import annotations

import json
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

CODE_HOST_MODEL = ROOT / 'Tivano/Core/Models/CodeHost.swift'
MERGE_REQUEST_LINK = ROOT / 'Tivano/Core/Models/MergeRequestLink.swift'
TEXT_SUPPORT = ROOT / 'Tivano/Core/Support/Text.swift'
CODE_HOST_CLI = ROOT / 'Tivano/Services/Git/CodeHostCLI.swift'
GIT_SERVICE = ROOT / 'Tivano/Services/Git/Git.swift'
GITHUB_API = ROOT / 'Tivano/Services/Git/GitHubAPI.swift'
GITHUB_CONNECTION = ROOT / 'Tivano/App/GitHubConnection.swift'
CODE_HOSTS_SECTION = ROOT / 'Tivano/App/Views/Settings/CodeHostsSection.swift'
CONNECTIONS_SETTINGS = ROOT / 'Tivano/App/Views/Settings/ConnectionsSettingsPage.swift'
ASSETS_ROOT = ROOT / 'Tivano/Resources/Assets.xcassets'

REQUIRED_SVG_ASSETS = (
    ('codehost-origin.imageset', 'codehost-origin.svg'),
    ('codehost-gitea.imageset', 'codehost-gitea.svg'),
)

SVG_DRAWING_TAGS = frozenset({
    'path', 'circle', 'rect', 'polygon', 'polyline', 'ellipse', 'line', 'g',
})

SHIMS_SWIFT = r'''import Foundation

struct FileEdit: Codable, Hashable, Sendable {
    var path: String
    var diff: String?
    var additions = 0
    var deletions = 0
}
'''

MAIN_SWIFT_TEMPLATE = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func nonEmptyText(_ value: String) -> String { value.trimmed }
func nonEmptyText(_ value: String?) -> String { value?.trimmed ?? "" }

func optionalText(_ value: String) -> String? { value.trimmed.nilIfEmpty }
func optionalText(_ value: String?) -> String? { value?.trimmed.nilIfEmpty }

func nonEmptyURLString(_ value: URL) -> String { value.absoluteString.trimmed }
func nonEmptyURLString(_ value: URL?) -> String { value?.absoluteString.trimmed ?? "" }
func nonEmptyURLString(_ value: String) -> String { value.trimmed }
func nonEmptyURLString(_ value: String?) -> String { value?.trimmed ?? "" }

func optionalURLString(_ value: URL) -> String? { value.absoluteString.trimmed.nilIfEmpty }
func optionalURLString(_ value: URL?) -> String? { value?.absoluteString.trimmed.nilIfEmpty }
func optionalURLString(_ value: String) -> String? { value.trimmed.nilIfEmpty }
func optionalURLString(_ value: String?) -> String? { value?.trimmed.nilIfEmpty }

func combineOutput(_ stdout: String, _ stderr: String) -> String {
    [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
}

func combineOptionalOutput(_ stdout: String?, _ stderr: String?) -> String? {
    let parts = [stdout, stderr].compactMap { $0 }.filter { !$0.isEmpty }
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
}

struct ParsedSignedIn {
    let account: String?
    let host: String?
    let webURL: String?
}

__ADAPTERS__

func testCodeHostIDMetadata() throws {
    let expectedTools: [(CodeHostID, String)] = [
        (.github, "gh"),
        (.cursorOrigin, "origin"),
        (.gitlab, "glab"),
        (.gitea, "tea"),
    ]
    var seenNames = Set<String>()
    var seenTools = Set<String>()

    for (host, expectedTool) in expectedTools {
        let displayName = nonEmptyText(host.displayName)
        let cliTool = nonEmptyText(host.cliTool)
        let iconAssetName = nonEmptyText(host.iconAssetName)
        let defaultWebURL = nonEmptyURLString(host.defaultWebURL)
        let installCommand = nonEmptyText(host.installCommand)
        let installDocsURL = nonEmptyURLString(host.installDocsURL)

        try require(!displayName.isEmpty, "\(host): displayName must be non-empty")
        try require(cliTool == expectedTool, "\(host): expected cliTool \(expectedTool), got \(cliTool)")
        try require(!iconAssetName.isEmpty, "\(host): iconAssetName must be non-empty")
        try require(
            !defaultWebURL.isEmpty && defaultWebURL.hasPrefix("https://"),
            "\(host): defaultWebURL must be a non-empty https URL, got \(defaultWebURL)"
        )
        try require(!installCommand.isEmpty, "\(host): installCommand must be non-empty")
        try require(
            !installDocsURL.isEmpty && installDocsURL.hasPrefix("https://"),
            "\(host): installDocsURL must be a non-empty https URL, got \(installDocsURL)"
        )

        seenNames.insert(displayName)
        seenTools.insert(cliTool)
    }

    try require(seenNames.count == 4, "all 4 CodeHostID cases must have distinct displayName values")
    try require(seenTools.count == 4, "all 4 CodeHostID cases must have distinct cliTool values")
    print("PASS CodeHostID metadata for all 4 hosts")
}

func testHostNormalizationAndCommands() throws {
    // Valid normalization cases
    try require(
        CodeHostID.normalizedHost("https://git.company.com/team/") == "git.company.com",
        "normalizedHost must strip https:// and trailing path"
    )
    try require(
        CodeHostID.normalizedHost("https://git.company.com/org/repo") == "git.company.com",
        "normalizedHost must strip https:// and nested path"
    )
    try require(
        CodeHostID.normalizedHost("http://git.company.com/") == "git.company.com",
        "normalizedHost must strip http:// and trailing slash"
    )
    try require(
        CodeHostID.normalizedHost("  git.company.com/team/  ") == "git.company.com",
        "normalizedHost must trim whitespace and trailing path"
    )
    try require(
        CodeHostID.normalizedHost("gitlab.com") == "gitlab.com",
        "normalizedHost must preserve plain host"
    )
    try require(
        CodeHostID.normalizedHost("") == nil && CodeHostID.normalizedHost("   ") == nil,
        "normalizedHost must return nil for empty or blank input"
    )

    // Shell injection rejection cases
    let injections = [
        "git.company.com;rm -rf /",
        "git.company.com|cat /etc/passwd",
        "git.company.com`whoami`",
        "git.company.com --evil",
        "git.company.com$(id)",
        "$HOME.company.com",
        "-oProxyCommand=evil",
        "--hostname=evil.com",
    ]
    for bad in injections {
        try require(
            CodeHostID.normalizedHost(bad) == nil,
            "normalizedHost must reject shell injection string: \(bad)"
        )
    }

    // loginCommand checks
    let githubLogin = callLoginCommand(.github, host: nil)
    try require(
        githubLogin.contains("gh") && githubLogin.contains("auth login"),
        "GitHub loginCommand unexpected: \(githubLogin)"
    )

    let originLogin = callLoginCommand(.cursorOrigin, host: nil)
    try require(
        originLogin.contains("origin") && originLogin.contains("auth login"),
        "Cursor Origin loginCommand unexpected: \(originLogin)"
    )

    let gitlabDefaultNil = callLoginCommand(.gitlab, host: nil)
    let gitlabDefaultHost = callLoginCommand(.gitlab, host: "gitlab.com")
    let gitlabDefaultURL = callLoginCommand(.gitlab, host: "https://gitlab.com/")
    for cmd in [gitlabDefaultNil, gitlabDefaultHost, gitlabDefaultURL] {
        try require(
            cmd.contains("glab") && cmd.contains("auth login") && !cmd.contains("--hostname"),
            "GitLab default loginCommand must omit --hostname, got: \(cmd)"
        )
    }

    let gitlabCustom = callLoginCommand(.gitlab, host: "https://git.company.com/team/")
    try require(
        gitlabCustom.contains("glab")
            && gitlabCustom.contains("auth login")
            && gitlabCustom.contains("--hostname")
            && gitlabCustom.contains("git.company.com")
            && !gitlabCustom.contains("https://")
            && !gitlabCustom.contains("/team"),
        "GitLab custom loginCommand must include normalized --hostname, got: \(gitlabCustom)"
    )

    let giteaDefault = callLoginCommand(.gitea, host: nil)
    try require(
        giteaDefault.contains("tea") && giteaDefault.contains("login") && !giteaDefault.contains("--url"),
        "Gitea default loginCommand unexpected: \(giteaDefault)"
    )

    let giteaCustom = callLoginCommand(.gitea, host: "https://git.company.com/team/")
    try require(
        giteaCustom.contains("tea")
            && giteaCustom.contains("--url https://git.company.com")
            && !giteaCustom.contains("/team"),
        "Gitea custom loginCommand must include --url https://<host>, got: \(giteaCustom)"
    )

    // Single-label intranet hostnames and explicit HTTP scheme preservation
    try require(
        CodeHostID.normalizedHost("gitserver") == "gitserver"
            && CodeHostID.normalizedHost("git-internal:3000") == "git-internal:3000"
            && CodeHostID.normalizedHost("12345") == nil
            && CodeHostID.normalizedHost("bad-") == nil,
        "normalizedHost must accept valid intranet hostnames and reject malformed labels"
    )
    try require(
        callLoginCommand(.gitlab, host: "gitserver") == "glab auth login --hostname gitserver",
        "GitLab loginCommand must accept single-label intranet host"
    )
    try require(
        callLoginCommand(.gitea, host: "http://gitea.local:3000/org") == "tea login add --url http://gitea.local:3000"
            && callLoginCommand(.gitea, host: "http://gitserver:3000") == "tea login add --url http://gitserver:3000"
            && CodeHostID.normalizedURL(from: "ftp://git.company.com") == nil,
        "Gitea loginCommand must preserve http:// scheme and reject non-HTTP schemes"
    )

    // Self-hosted remote forge resolution and multi-host parsing
    try require(
        CodeHostID.remoteHost(from: "git@git.company.com:team/app.git") == "git.company.com"
            && CodeHostID.remoteHost(from: "ssh://git@gitserver:2222/team/app.git") == "gitserver"
            && CodeHostID.remoteHost(from: "http://gitea.local:3000/team/app.git") == "gitea.local",
        "remoteHost must parse SSH and HTTP(S) remotes"
    )
    let resolvedSelfHostedGitLab = CodeHostID.resolveForge(
        remote: "git@git.company.com:team/app.git",
        configuredHosts: ["git.company.com": .gitlab]
    )
    try require(
        resolvedSelfHostedGitLab == .gitlab,
        "resolveForge must classify configured self-hosted GitLab remote as .gitlab, got \(resolvedSelfHostedGitLab)"
    )
    let resolvedOrigin = CodeHostID.resolveForge(
        remote: "git@origin.cursor.com:elijah/app.git",
        configuredHosts: ["origin.cursor.com": .gitlab]
    )
    try require(
        resolvedOrigin == .cursorOrigin,
        "resolveForge must keep Cursor Origin precedence"
    )
    let parsedGitLabHosts = CodeHostCLIParser.parseGitLabHosts(output: """
    gitlab.com
      ✓ Logged in to gitlab.com as alice (/Users/alice/.config/glab-cli/config.yml)
    git.company.com
      ✓ Logged in to git.company.com as bob (/Users/bob/.config/glab-cli/config.yml)
    """)
    try require(
        parsedGitLabHosts == ["gitlab.com", "git.company.com"],
        "parseGitLabHosts must return all logged-in hosts, got \(parsedGitLabHosts)"
    )

    for bad in injections {
        let safeGitLab = callLoginCommand(.gitlab, host: bad)
        try require(
            safeGitLab == gitlabDefaultNil && !safeGitLab.contains("--hostname"),
            "GitLab loginCommand must fall back safely for injection \(bad), got: \(safeGitLab)"
        )
        let safeGitea = callLoginCommand(.gitea, host: bad)
        try require(
            safeGitea == giteaDefault && !safeGitea.contains("--url"),
            "Gitea loginCommand must fall back safely for injection \(bad), got: \(safeGitea)"
        )
    }

    // logoutCommandPreview checks
    let originLogout = callLogoutCommandPreview(.cursorOrigin, host: nil)
    try require(
        originLogout.contains("origin") && originLogout.contains("logout"),
        "Cursor Origin logoutCommandPreview unexpected: \(originLogout)"
    )

    let gitlabLogoutDefault = callLogoutCommandPreview(.gitlab, host: nil)
    try require(
        gitlabLogoutDefault.contains("glab") && gitlabLogoutDefault.contains("logout"),
        "GitLab logoutCommandPreview unexpected: \(gitlabLogoutDefault)"
    )

    let giteaLogoutDefault = callLogoutCommandPreview(.gitea, host: nil)
    try require(
        giteaLogoutDefault.contains("tea") && giteaLogoutDefault.contains("logout"),
        "Gitea logoutCommandPreview unexpected: \(giteaLogoutDefault)"
    )

    if logoutPreviewAcceptsHost {
        let gitlabLogoutCustom = callLogoutCommandPreview(.gitlab, host: "https://git.company.com/team/")
        try require(
            gitlabLogoutCustom.contains("glab")
                && gitlabLogoutCustom.contains("logout")
                && gitlabLogoutCustom.contains("git.company.com")
                && !gitlabLogoutCustom.contains("https://")
                && !gitlabLogoutCustom.contains("/team"),
            "GitLab custom logoutCommandPreview must normalize custom host, got: \(gitlabLogoutCustom)"
        )

        for bad in injections {
            let safeGitLabLogout = callLogoutCommandPreview(.gitlab, host: bad)
            try require(
                safeGitLabLogout == gitlabLogoutDefault
                    && !safeGitLabLogout.contains(";")
                    && !safeGitLabLogout.contains("|")
                    && !safeGitLabLogout.contains("`")
                    && !safeGitLabLogout.contains("$")
                    && !safeGitLabLogout.contains("evil"),
                "GitLab logoutCommandPreview must fall back safely for injection \(bad), got: \(safeGitLabLogout)"
            )
            let safeGiteaLogout = callLogoutCommandPreview(.gitea, host: bad)
            try require(
                safeGiteaLogout == giteaLogoutDefault
                    && !safeGiteaLogout.contains(";")
                    && !safeGiteaLogout.contains("|")
                    && !safeGiteaLogout.contains("`")
                    && !safeGiteaLogout.contains("$")
                    && !safeGiteaLogout.contains("evil"),
                "Gitea logoutCommandPreview must fall back safely for injection \(bad), got: \(safeGiteaLogout)"
            )
        }
    }

    print("PASS normalizedHost, loginCommand, logoutCommandPreview and shell-injection rejection")
}

func testParseOriginStatus() throws {
    // 1. Valid ANSI-colored token + account
    let ansiValid = "\u{1B}[32m✓\u{1B}[0m Token:   \u{1B}[32mvalid\u{1B}[0m\n  Account: \u{1B}[1melijah77.x@outlook.com\u{1B}[0m\n"
    let signedInANSI = callParseOriginStatus(stdout: ansiValid, stderr: "", succeeded: true)
    guard let parsedANSI = extractSignedIn(signedInANSI) else {
        throw CheckFailure("parseOriginStatus: expected .signedIn for ANSI valid output, got \(signedInANSI)")
    }
    try require(
        parsedANSI.account == "elijah77.x@outlook.com",
        "parseOriginStatus: expected account elijah77.x@outlook.com, got \(String(describing: parsedANSI.account))"
    )

    // 2. Valid token without account
    let validNoAccount = callParseOriginStatus(stdout: "Token: valid\n", stderr: "", succeeded: true)
    guard let parsedNoAccount = extractSignedIn(validNoAccount) else {
        throw CheckFailure("parseOriginStatus: expected .signedIn for valid token without account, got \(validNoAccount)")
    }
    try require(
        parsedNoAccount.account == nil,
        "parseOriginStatus: expected nil account when Account line is absent, got \(String(describing: parsedNoAccount.account))"
    )

    // 3. Expired / 401 output
    let expiredStatus = callParseOriginStatus(
        stdout: "Token: expired\n",
        stderr: "Error: HTTP 401 Unauthorized\n",
        succeeded: false
    )
    try require(
        isExpired(expiredStatus),
        "parseOriginStatus: expected .expired for expired/401 output, got \(expiredStatus)"
    )

    let unauthorizedStatus = callParseOriginStatus(
        stdout: "",
        stderr: "HTTP 401 Unauthorized: token expired\n",
        succeeded: false
    )
    try require(
        isExpired(unauthorizedStatus),
        "parseOriginStatus: expected .expired for 401 Unauthorized output, got \(unauthorizedStatus)"
    )

    // 4. Signed-out / failure output
    let signedOutMsg = callParseOriginStatus(
        stdout: "Not logged in. Run `origin auth login`.\n",
        stderr: "",
        succeeded: false
    )
    try require(
        isSignedOut(signedOutMsg),
        "parseOriginStatus: expected .signedOut for not-logged-in output, got \(signedOutMsg)"
    )

    let signedOutEmpty = callParseOriginStatus(stdout: "", stderr: "", succeeded: false)
    try require(
        isSignedOut(signedOutEmpty),
        "parseOriginStatus: expected .signedOut for empty failure output, got \(signedOutEmpty)"
    )

    let signedOutMissingToken = callParseOriginStatus(stdout: "Token: missing\n", stderr: "", succeeded: true)
    try require(
        isSignedOut(signedOutMissingToken),
        "parseOriginStatus: expected .signedOut when token is not valid, got \(signedOutMissingToken)"
    )

    print("PASS CodeHostCLIParser.parseOriginStatus")
}

func testParseGitLabStatus() throws {
    // 1. Standard gitlab.com logged-in output (glab commonly prints status on stderr)
    let gitlabDefault = """
    gitlab.com
      ✓ Logged in to gitlab.com as alice (/Users/alice/.config/glab-cli/config.yml)
      ✓ Git operations for gitlab.com configured to use https protocol.
      ✓ API calls for gitlab.com are made over https protocol.
      ✓ REST API Endpoint: https://gitlab.com/api/v4/
      ✓ Token: **************************
    """
    let defaultStatus = callParseGitLabStatus(stdout: "", stderr: gitlabDefault, succeeded: true)
    guard let parsedDefault = extractSignedIn(defaultStatus) else {
        throw CheckFailure("parseGitLabStatus: expected .signedIn for gitlab.com output, got \(defaultStatus)")
    }
    try require(
        parsedDefault.account == "@alice",
        "parseGitLabStatus: expected account @alice, got \(String(describing: parsedDefault.account))"
    )
    if signedInHasHost {
        try require(
            parsedDefault.host == "gitlab.com",
            "parseGitLabStatus: expected host gitlab.com, got \(String(describing: parsedDefault.host))"
        )
    }
    if signedInHasWebURL {
        try require(
            parsedDefault.webURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "https://gitlab.com",
            "parseGitLabStatus: expected webURL https://gitlab.com, got \(String(describing: parsedDefault.webURL))"
        )
    }

    // 2. Self-hosted GitLab output
    let gitlabSelfHosted = """
    git.company.com
      ✓ Logged in to git.company.com as bob (/Users/bob/.config/glab-cli/config.yml)
      ✓ Git operations for git.company.com configured to use ssh protocol.
      ✓ REST API Endpoint: https://git.company.com/api/v4/
      ✓ Token: **************************
    """
    let selfHostedStatus = callParseGitLabStatus(stdout: gitlabSelfHosted, stderr: "", succeeded: true)
    guard let parsedSelfHosted = extractSignedIn(selfHostedStatus) else {
        throw CheckFailure("parseGitLabStatus: expected .signedIn for self-hosted output, got \(selfHostedStatus)")
    }
    try require(
        parsedSelfHosted.account == "@bob",
        "parseGitLabStatus: expected account @bob, got \(String(describing: parsedSelfHosted.account))"
    )
    if signedInHasHost {
        try require(
            parsedSelfHosted.host == "git.company.com",
            "parseGitLabStatus: expected host git.company.com, got \(String(describing: parsedSelfHosted.host))"
        )
    }
    if signedInHasWebURL {
        try require(
            parsedSelfHosted.webURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "https://git.company.com",
            "parseGitLabStatus: expected webURL https://git.company.com, got \(String(describing: parsedSelfHosted.webURL))"
        )
    }

    // 3. ANSI escape codes
    let gitlabANSI = "\u{1B}[1mgit.company.com\u{1B}[0m\n  \u{1B}[32m✓\u{1B}[0m Logged in to \u{1B}[1mgit.company.com\u{1B}[0m as \u{1B}[36mcarol\u{1B}[0m (/Users/carol/.config/glab-cli/config.yml)\n  \u{1B}[32m✓\u{1B}[0m Token: **************************\n"
    let ansiStatus = callParseGitLabStatus(stdout: "", stderr: gitlabANSI, succeeded: true)
    guard let parsedANSI = extractSignedIn(ansiStatus) else {
        throw CheckFailure("parseGitLabStatus: expected .signedIn for ANSI output, got \(ansiStatus)")
    }
    try require(
        parsedANSI.account == "@carol",
        "parseGitLabStatus: expected account @carol from ANSI output, got \(String(describing: parsedANSI.account))"
    )
    if signedInHasHost {
        try require(
            parsedANSI.host == "git.company.com",
            "parseGitLabStatus: expected host git.company.com from ANSI output, got \(String(describing: parsedANSI.host))"
        )
    }
    if signedInHasWebURL {
        try require(
            parsedANSI.webURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "https://git.company.com",
            "parseGitLabStatus: expected webURL https://git.company.com from ANSI output, got \(String(describing: parsedANSI.webURL))"
        )
    }

    // 4. Invalid / 401 expired token output
    let gitlabExpired = """
    gitlab.com
      x gitlab.com: api call failed: GET https://gitlab.com/api/v4/user: 401 {message: 401 Unauthorized}
      ! Token: ************************** (invalid token)
    """
    let expiredStatus = callParseGitLabStatus(stdout: "", stderr: gitlabExpired, succeeded: false)
    try require(
        isExpired(expiredStatus),
        "parseGitLabStatus: expected .expired for 401/invalid token output, got \(expiredStatus)"
    )

    // 5. Signed-out output
    let gitlabSignedOut = """
    gitlab.com
      x No token found (checked config file, GITLAB_TOKEN, GITLAB_ACCESS_TOKEN, OAUTH_TOKEN).
    """
    let signedOutStatus = callParseGitLabStatus(stdout: "", stderr: gitlabSignedOut, succeeded: false)
    try require(
        isSignedOut(signedOutStatus),
        "parseGitLabStatus: expected .signedOut for missing token output, got \(signedOutStatus)"
    )

    let signedOutEmpty = callParseGitLabStatus(stdout: "", stderr: "", succeeded: false)
    try require(
        isSignedOut(signedOutEmpty),
        "parseGitLabStatus: expected .signedOut for empty failure output, got \(signedOutEmpty)"
    )

    print("PASS CodeHostCLIParser.parseGitLabStatus")
}

func testParseGiteaStatus() throws {
    // 1. ASCII pipe table with multiple logins choosing DEFAULT=true
    let asciiTable = """
    +----------+-------------------------+--------------+-------+---------+
    | NAME     | URL                     | SSH HOST     | USER  | DEFAULT |
    +----------+-------------------------+--------------+-------+---------+
    | work     | https://git.work.io     | git.work.io  | bob   | false   |
    | codeberg | https://codeberg.org    | codeberg.org | alice | true    |
    +----------+-------------------------+--------------+-------+---------+
    """
    let asciiStatus = callParseGiteaStatus(
        loginsStdout: asciiTable,
        loginsStderr: "",
        loginsSucceeded: true,
        whoamiStdout: nil,
        whoamiStderr: nil,
        whoamiSucceeded: false
    )
    guard let parsedASCII = extractSignedIn(asciiStatus) else {
        throw CheckFailure("parseGiteaStatus: expected .signedIn for ASCII pipe table, got \(asciiStatus)")
    }
    try require(
        parsedASCII.account == "@alice",
        "parseGiteaStatus: expected DEFAULT=true user @alice from ASCII table, got \(String(describing: parsedASCII.account))"
    )
    if signedInHasHost {
        try require(
            parsedASCII.host == "codeberg.org",
            "parseGiteaStatus: expected host codeberg.org from ASCII table, got \(String(describing: parsedASCII.host))"
        )
    }
    if signedInHasWebURL {
        try require(
            parsedASCII.webURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "https://codeberg.org",
            "parseGiteaStatus: expected webURL https://codeberg.org from ASCII table, got \(String(describing: parsedASCII.webURL))"
        )
    }

    // 2. Unicode box-drawing table with multiple logins choosing DEFAULT=true
    let unicodeTable = """
    ┌──────────┬───────────────────────────┬───────────────────┬───────┬─────────┐
    │ NAME     │ URL                       │ SSH HOST          │ USER  │ DEFAULT │
    ├──────────┼───────────────────────────┼───────────────────┼───────┼─────────┤
    │ staging  │ https://git.staging.dev   │ git.staging.dev   │ dev   │ false   │
    │ primary  │ https://gitea.example.com │ gitea.example.com │ dana  │ true    │
    └──────────┴───────────────────────────┴───────────────────┴───────┴─────────┘
    """
    let unicodeStatus = callParseGiteaStatus(
        loginsStdout: unicodeTable,
        loginsStderr: "",
        loginsSucceeded: true,
        whoamiStdout: nil,
        whoamiStderr: nil,
        whoamiSucceeded: false
    )
    guard let parsedUnicode = extractSignedIn(unicodeStatus) else {
        throw CheckFailure("parseGiteaStatus: expected .signedIn for Unicode box table, got \(unicodeStatus)")
    }
    try require(
        parsedUnicode.account == "@dana",
        "parseGiteaStatus: expected DEFAULT=true user @dana from Unicode table, got \(String(describing: parsedUnicode.account))"
    )
    if signedInHasHost {
        try require(
            parsedUnicode.host == "gitea.example.com",
            "parseGiteaStatus: expected host gitea.example.com from Unicode table, got \(String(describing: parsedUnicode.host))"
        )
    }
    if signedInHasWebURL {
        try require(
            parsedUnicode.webURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "https://gitea.example.com",
            "parseGiteaStatus: expected webURL https://gitea.example.com from Unicode table, got \(String(describing: parsedUnicode.webURL))"
        )
    }

    // 3. Single non-default login fallback
    let singleNonDefault = """
    +------+-------------------------+-----------------+------+---------+
    | NAME | URL                     | SSH HOST        | USER | DEFAULT |
    +------+-------------------------+-----------------+------+---------+
    | solo | https://gitea.local.dev | gitea.local.dev | erin | false   |
    +------+-------------------------+-----------------+------+---------+
    """
    let singleStatus = callParseGiteaStatus(
        loginsStdout: singleNonDefault,
        loginsStderr: "",
        loginsSucceeded: true,
        whoamiStdout: nil,
        whoamiStderr: nil,
        whoamiSucceeded: false
    )
    guard let parsedSingle = extractSignedIn(singleStatus) else {
        throw CheckFailure("parseGiteaStatus: expected .signedIn for single non-default login, got \(singleStatus)")
    }
    try require(
        parsedSingle.account == "@erin",
        "parseGiteaStatus: expected fallback user @erin, got \(String(describing: parsedSingle.account))"
    )
    if signedInHasHost {
        try require(
            parsedSingle.host == "gitea.local.dev",
            "parseGiteaStatus: expected fallback host gitea.local.dev, got \(String(describing: parsedSingle.host))"
        )
    }
    if signedInHasWebURL {
        try require(
            parsedSingle.webURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "https://gitea.local.dev",
            "parseGiteaStatus: expected fallback webURL https://gitea.local.dev, got \(String(describing: parsedSingle.webURL))"
        )
    }

    // 4. tea whoami fallback
    let whoamiStatus = callParseGiteaWhoamiFallback(usernameOutput: "frank\n")
    guard let parsedWhoami = extractSignedIn(whoamiStatus) else {
        throw CheckFailure("parseGiteaStatus: expected .signedIn for tea whoami fallback, got \(whoamiStatus)")
    }
    try require(
        parsedWhoami.account == "@frank",
        "parseGiteaStatus: expected account @frank from tea whoami fallback, got \(String(describing: parsedWhoami.account))"
    )

    // 5. Expired / 401 error
    let expiredStatus = callParseGiteaStatus(
        loginsStdout: "",
        loginsStderr: "Error: 401 Unauthorized: token expired\n",
        loginsSucceeded: false,
        whoamiStdout: nil,
        whoamiStderr: "Error: 401 Unauthorized: token expired\n",
        whoamiSucceeded: false
    )
    try require(
        isExpired(expiredStatus),
        "parseGiteaStatus: expected .expired for 401 error, got \(expiredStatus)"
    )

    // 6. "No logins" / empty failure
    let noLoginsSuccess = callParseGiteaStatus(
        loginsStdout: "No logins\n",
        loginsStderr: "",
        loginsSucceeded: true,
        whoamiStdout: nil,
        whoamiStderr: nil,
        whoamiSucceeded: false
    )
    try require(
        isSignedOut(noLoginsSuccess),
        "parseGiteaStatus: expected .signedOut for 'No logins' output, got \(noLoginsSuccess)"
    )

    let noLoginsFailure = callParseGiteaStatus(
        loginsStdout: "",
        loginsStderr: "No logins configured\n",
        loginsSucceeded: false,
        whoamiStdout: nil,
        whoamiStderr: nil,
        whoamiSucceeded: false
    )
    try require(
        isSignedOut(noLoginsFailure),
        "parseGiteaStatus: expected .signedOut for 'No logins' failure, got \(noLoginsFailure)"
    )

    let emptyFailure = callParseGiteaStatus(
        loginsStdout: "",
        loginsStderr: "",
        loginsSucceeded: false,
        whoamiStdout: nil,
        whoamiStderr: nil,
        whoamiSucceeded: false
    )
    try require(
        isSignedOut(emptyFailure),
        "parseGiteaStatus: expected .signedOut for empty failure, got \(emptyFailure)"
    )

    print("PASS CodeHostCLIParser.parseGiteaStatus")
}

do {
    try testCodeHostIDMetadata()
    try testHostNormalizationAndCommands()
    try testParseOriginStatus()
    try testParseGitLabStatus()
    try testParseGiteaStatus()
    print("OK: CodeHost model and CLI parser checks passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter and identifier matching ignores literal contents.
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
                if ch == '(':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
                elif ch == ')':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                    if interp_stack[-1][1] == 0:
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

    return ''.join(code_chars), ''.join(mask_chars)


def find_matching_delim(
    masked: str,
    open_index: int,
    open_char: str,
    close_char: str,
    label: str,
) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        fail(f'expected {open_char!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    fail(f'unbalanced {open_char}{close_char} in {label}')
    return -1


def collect_type_bodies(
    code: str,
    masked: str,
    type_name: str,
    kinds: str = 'enum|struct|class|extension',
) -> list[tuple[str, str]]:
    """Return list of (body_code, body_masked) for every declaration/extension of type_name."""
    pattern = re.compile(
        rf'(?m)^[ \t]*(?:(?:public|internal|private|fileprivate|final|indirect|nonisolated)\s+)*'
        rf'(?:{kinds})\s+{re.escape(type_name)}\b[^{{]*\{{'
    )
    bodies: list[tuple[str, str]] = []
    for match in pattern.finditer(masked):
        open_brace = match.end() - 1
        close_brace = find_matching_delim(masked, open_brace, '{', '}', f'{type_name} body')
        bodies.append((code[open_brace + 1:close_brace], masked[open_brace + 1:close_brace]))
    return bodies


def top_level_slice(code: str, masked: str) -> tuple[str, str]:
    """Replace nested `{ ... }` blocks inside a type body with spaces (keeping newlines)."""
    out_code: list[str] = []
    out_mask: list[str] = []
    depth = 0
    for ch_code, ch_mask in zip(code, masked):
        if ch_mask == '{':
            depth += 1
            out_code.append(' ')
            out_mask.append(' ')
        elif ch_mask == '}':
            depth = max(0, depth - 1)
            out_code.append(' ')
            out_mask.append(' ')
        elif depth == 0:
            out_code.append(ch_code)
            out_mask.append(ch_mask)
        else:
            nl = '\n' if ch_code == '\n' else ' '
            out_code.append(nl)
            out_mask.append(nl)
    return ''.join(out_code), ''.join(out_mask)


def split_top_level(text: str, sep: str = ',') -> list[str]:
    parts: list[str] = []
    buf: list[str] = []
    paren = 0
    bracket = 0
    angle = 0
    brace = 0
    in_quote = False
    escaped = False
    for ch in text:
        if in_quote:
            buf.append(ch)
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_quote = False
            continue
        if ch == '"':
            in_quote = True
            buf.append(ch)
        elif ch == '(':
            paren += 1
            buf.append(ch)
        elif ch == ')':
            paren = max(0, paren - 1)
            buf.append(ch)
        elif ch == '[':
            bracket += 1
            buf.append(ch)
        elif ch == ']':
            bracket = max(0, bracket - 1)
            buf.append(ch)
        elif ch == '<':
            angle += 1
            buf.append(ch)
        elif ch == '>':
            angle = max(0, angle - 1)
            buf.append(ch)
        elif ch == '{':
            brace += 1
            buf.append(ch)
        elif ch == '}':
            brace = max(0, brace - 1)
            buf.append(ch)
        elif ch == sep and paren == 0 and bracket == 0 and angle == 0 and brace == 0:
            parts.append(''.join(buf))
            buf = []
        else:
            buf.append(ch)
    parts.append(''.join(buf))
    return parts


def find_top_level_char(text: str, target: str) -> int:
    paren = 0
    bracket = 0
    angle = 0
    brace = 0
    in_quote = False
    escaped = False
    for idx, ch in enumerate(text):
        if in_quote:
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_quote = False
            continue
        if ch == '"':
            in_quote = True
        elif ch == '(':
            paren += 1
        elif ch == ')':
            paren = max(0, paren - 1)
        elif ch == '[':
            bracket += 1
        elif ch == ']':
            bracket = max(0, bracket - 1)
        elif ch == '<':
            angle += 1
        elif ch == '>':
            angle = max(0, angle - 1)
        elif ch == '{':
            brace += 1
        elif ch == '}':
            brace = max(0, brace - 1)
        elif ch == target and paren == 0 and bracket == 0 and angle == 0 and brace == 0:
            return idx
    return -1


def parse_swift_params(raw_params: str) -> list[dict[str, object]]:
    params: list[dict[str, object]] = []
    for chunk in split_top_level(raw_params, ','):
        item = chunk.strip()
        if not item:
            continue
        colon = find_top_level_char(item, ':')
        if colon < 0:
            fail(f'could not parse Swift parameter {item!r} in ({raw_params})')
        left = item[:colon].strip()
        right = item[colon + 1:].strip()
        tokens = left.split()
        if len(tokens) == 1:
            ext_label = tokens[0]
            int_name = tokens[0]
        elif len(tokens) >= 2:
            ext_label = tokens[-2]
            int_name = tokens[-1]
        else:
            fail(f'could not parse Swift parameter names in {item!r}')
            return []

        eq = find_top_level_char(right, '=')
        if eq >= 0:
            type_str = right[:eq].strip()
            has_default = True
        else:
            type_str = right.strip()
            has_default = False

        type_str = re.sub(r'^(?:inout|borrowing|consuming|@escaping|@autoclosure|@Sendable)\s+', '', type_str).strip()
        is_optional = type_str.endswith('?') or (type_str.startswith('Optional<') and type_str.endswith('>'))
        if type_str.endswith('?'):
            base_type = type_str[:-1].strip()
        elif type_str.startswith('Optional<') and type_str.endswith('>'):
            base_type = type_str[len('Optional<'):-1].strip()
        else:
            base_type = type_str

        params.append({
            'ext': ext_label,
            'name': int_name,
            'type': type_str,
            'base_type': base_type,
            'optional': is_optional,
            'has_default': has_default,
        })
    return params


def find_method_signature(
    bodies: list[tuple[str, str]],
    method_name: str,
    owner_label: str,
) -> dict[str, object] | None:
    pattern = re.compile(
        rf'\b(?P<static>static\s+|class\s+)?func\s+{re.escape(method_name)}\s*(?:<[^>]*>\s*)?\('
    )
    for body_code, body_masked in bodies:
        top_code, top_mask = top_level_slice(body_code, body_masked)
        match = pattern.search(top_mask)
        if not match:
            continue
        open_paren = match.end() - 1
        close_paren = find_matching_delim(
            top_mask, open_paren, '(', ')', f'{owner_label}.{method_name}(...)'
        )
        raw_params = top_code[open_paren + 1:close_paren]
        after = top_code[close_paren + 1:]
        ret_match = re.match(r'\s*(?:async\s+)?(?:throws\s+)?->\s*([^\n{]+)', after)
        return_type = ret_match.group(1).strip() if ret_match else 'Void'
        return {
            'is_static': bool(match.group('static')),
            'params': parse_swift_params(raw_params),
            'return_type': return_type,
        }
    return None


def find_property_decl(bodies: list[tuple[str, str]], prop_name: str) -> str | None:
    pattern = re.compile(
        rf'(?m)^[ \t]*(?:(?:public|internal|private|fileprivate|static|nonisolated)\s+)*(?:var|let)\s+'
        rf'{re.escape(prop_name)}\b(?:\s*:\s*([^={{;\n]+))?'
    )
    for body_code, body_masked in bodies:
        top_code, top_mask = top_level_slice(body_code, body_masked)
        match = pattern.search(top_mask)
        if match:
            start, end = match.span()
            return top_code[start:end].strip()
    return None


def list_instance_properties(bodies: list[tuple[str, str]]) -> list[str]:
    names: list[str] = []
    pattern = re.compile(
        r'(?m)^[ \t]*(?:(?:public|internal|private|fileprivate|nonisolated)\s+)*(var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\b'
    )
    for body_code, body_masked in bodies:
        _, top_mask = top_level_slice(body_code, body_masked)
        for line in top_mask.splitlines():
            stripped = line.lstrip()
            if re.match(r'^(?:(?:public|internal|private|fileprivate|nonisolated)\s+)*static\b', stripped):
                continue
            match = pattern.match(line)
            if match:
                name = match.group(2)
                if name not in names:
                    names.append(name)
    return names


def parse_enum_cases(bodies: list[tuple[str, str]], enum_label: str) -> dict[str, str | None]:
    cases: dict[str, str | None] = {}
    for body_code, body_masked in bodies:
        top_code, top_mask = top_level_slice(body_code, body_masked)
        n = len(top_mask)
        for match in re.finditer(r'\bcase\s+', top_mask):
            pos = match.end()
            while pos < n:
                while pos < n and top_mask[pos] in ' \t':
                    pos += 1
                id_match = re.match(r'[A-Za-z_][A-Za-z0-9_]*', top_mask[pos:])
                if not id_match:
                    break
                case_name = id_match.group(0)
                pos += len(case_name)
                while pos < n and top_mask[pos] in ' \t':
                    pos += 1
                assoc: str | None = None
                if pos < n and top_mask[pos] == '(':
                    close_paren = find_matching_delim(
                        top_mask, pos, '(', ')', f'{enum_label}.{case_name}'
                    )
                    assoc = top_code[pos + 1:close_paren].strip()
                    pos = close_paren + 1
                cases[case_name] = assoc
                while pos < n and top_mask[pos] in ' \t':
                    pos += 1
                if pos < n and top_mask[pos] == '=':
                    while pos < n and top_mask[pos] not in ',\n;':
                        pos += 1
                if pos < n and top_mask[pos] == ',':
                    pos += 1
                    while pos < n and top_mask[pos].isspace():
                        pos += 1
                    continue
                break
    return cases


def parse_tuple_elements(assoc: str) -> list[tuple[str | None, str]]:
    elements: list[tuple[str | None, str]] = []
    for chunk in split_top_level(assoc, ','):
        item = chunk.strip()
        if not item:
            continue
        colon = find_top_level_char(item, ':')
        if colon >= 0:
            label = item[:colon].strip()
            rest = item[colon + 1:].strip()
            eq = find_top_level_char(rest, '=')
            type_str = rest[:eq].strip() if eq >= 0 else rest
            elements.append((None if label == '_' else label, type_str))
        else:
            eq = find_top_level_char(item, '=')
            type_str = item[:eq].strip() if eq >= 0 else item
            elements.append((None, type_str))
    return elements


def format_call_arg(ext: str, expr: str) -> str:
    return expr if ext == '_' else f'{ext}: {expr}'


def build_command_adapter(
    id_bodies: list[tuple[str, str]],
    member_name: str,
    helper_name: str,
) -> tuple[str, bool]:
    sig = find_method_signature(id_bodies, member_name, 'CodeHostID')
    if sig is not None:
        params = sig['params']
        assert isinstance(params, list)
        is_static = bool(sig['is_static'])
        call_args: list[str] = []
        used_host = False
        for param in params:
            assert isinstance(param, dict)
            ext = str(param['ext'])
            name = str(param['name'])
            base_type = str(param['base_type'])
            optional = bool(param['optional'])
            has_default = bool(param['has_default'])

            if is_static and base_type == 'CodeHostID':
                call_args.append(format_call_arg(ext, 'id'))
            elif not used_host and base_type == 'String' and (
                'host' in ext.lower()
                or 'host' in name.lower()
                or len(params) == 1
                or (is_static and len(params) == 2)
            ):
                expr = 'host' if optional else '(host ?? "")'
                call_args.append(format_call_arg(ext, expr))
                used_host = True
            elif has_default:
                continue
            elif optional:
                call_args.append(format_call_arg(ext, 'nil'))
            else:
                fail(
                    f'CodeHostID.{member_name}: unrecognized required parameter '
                    f'{ext} {name}: {param["type"]}'
                )
        receiver = 'CodeHostID' if is_static else 'id'
        args_str = ', '.join(call_args)
        fn = (
            f'func {helper_name}(_ id: CodeHostID, host: String?) -> String {{\n'
            f'    nonEmptyText({receiver}.{member_name}({args_str}))\n'
            f'}}'
        )
        return fn, used_host

    prop = find_property_decl(id_bodies, member_name)
    if prop is not None:
        fn = (
            f'func {helper_name}(_ id: CodeHostID, host: String?) -> String {{\n'
            f'    _ = host\n'
            f'    return nonEmptyText(id.{member_name})\n'
            f'}}'
        )
        return fn, False

    fail(f'Tivano/Core/Models/CodeHost.swift: missing CodeHostID.{member_name}')
    return '', False


def build_group_arg_bindings(
    group_params: list[dict[str, object]],
    stdout_expr: str,
    stderr_expr: str,
    succeeded_expr: str,
    allow_optional_strings: bool,
    method_label: str,
) -> dict[int, str]:
    """Map parameter index -> Swift argument expression for one CLI result group."""
    bindings: dict[int, str] = {}
    string_params: list[tuple[int, dict[str, object]]] = []

    for idx, param in enumerate(group_params):
        base_type = str(param['base_type'])
        optional = bool(param['optional'])
        if base_type == 'Bool':
            bindings[idx] = succeeded_expr
        elif base_type == 'Int32':
            bindings[idx] = f'Int32({succeeded_expr} ? 0 : 1)'
        elif base_type == 'Int':
            bindings[idx] = f'({succeeded_expr} ? 0 : 1)'
        elif base_type == 'String':
            string_params.append((idx, param))
        elif bool(param['has_default']):
            continue
        elif optional:
            bindings[idx] = 'nil'
        else:
            fail(f'{method_label}: unsupported parameter {param["ext"]} {param["name"]}: {param["type"]}')

    if len(string_params) == 1:
        idx, param = string_params[0]
        if allow_optional_strings and bool(param['optional']):
            bindings[idx] = f'combineOptionalOutput({stdout_expr}, {stderr_expr})'
        elif allow_optional_strings:
            bindings[idx] = f'combineOutput({stdout_expr} ?? "", {stderr_expr} ?? "")'
        else:
            bindings[idx] = f'combineOutput({stdout_expr}, {stderr_expr})'
    elif len(string_params) == 2:
        err_indices = [
            idx for idx, param in string_params
            if 'err' in str(param['ext']).lower() or 'err' in str(param['name']).lower()
        ]
        if len(err_indices) == 1:
            err_idx = err_indices[0]
            out_idx = [idx for idx, _ in string_params if idx != err_idx][0]
        else:
            out_idx = string_params[0][0]
            err_idx = string_params[1][0]
        out_param = dict(string_params)[out_idx]
        err_param = dict(string_params)[err_idx]
        if allow_optional_strings and not bool(out_param['optional']):
            bindings[out_idx] = f'({stdout_expr} ?? "")'
        else:
            bindings[out_idx] = stdout_expr
        if allow_optional_strings and not bool(err_param['optional']):
            bindings[err_idx] = f'({stderr_expr} ?? "")'
        else:
            bindings[err_idx] = stderr_expr
    elif len(string_params) > 2:
        fail(f'{method_label}: expected at most 2 String parameters in CLI result group, got {len(string_params)}')

    return bindings


def build_single_status_parser_adapter(
    parser_bodies: list[tuple[str, str]],
    method_name: str,
    helper_name: str,
) -> tuple[str, str]:
    sig = find_method_signature(parser_bodies, method_name, 'CodeHostCLIParser')
    if sig is None:
        fail(f'Tivano/Core/Models/CodeHost.swift: missing CodeHostCLIParser.{method_name}')
        return '', ''

    params = sig['params']
    assert isinstance(params, list)
    return_type = str(sig['return_type'])
    receiver = 'CodeHostCLIParser' if bool(sig['is_static']) else 'CodeHostCLIParser()'

    primary_params: list[tuple[int, dict[str, object]]] = []
    skipped_indices: set[int] = set()
    nil_indices: set[int] = set()

    for idx, param in enumerate(params):
        assert isinstance(param, dict)
        key = (str(param['ext']) if str(param['ext']) != '_' else str(param['name'])).lower()
        base_type = str(param['base_type'])
        if base_type == 'String' and ('host' in key or 'domain' in key or 'url' in key):
            if bool(param['has_default']):
                skipped_indices.add(idx)
                continue
            if bool(param['optional']):
                nil_indices.add(idx)
                continue
        primary_params.append((idx, param))

    raw_bindings = build_group_arg_bindings(
        [p for _, p in primary_params],
        stdout_expr='stdout',
        stderr_expr='stderr',
        succeeded_expr='succeeded',
        allow_optional_strings=False,
        method_label=f'CodeHostCLIParser.{method_name}',
    )
    index_map = {orig_idx: raw_bindings[pos] for pos, (orig_idx, _) in enumerate(primary_params) if pos in raw_bindings}

    call_args: list[str] = []
    for idx, param in enumerate(params):
        assert isinstance(param, dict)
        ext = str(param['ext'])
        if idx in skipped_indices:
            continue
        if idx in nil_indices:
            call_args.append(format_call_arg(ext, 'nil'))
        elif idx in index_map:
            call_args.append(format_call_arg(ext, index_map[idx]))
        elif bool(param['has_default']):
            continue
        elif bool(param['optional']):
            call_args.append(format_call_arg(ext, 'nil'))
        else:
            fail(f'CodeHostCLIParser.{method_name}: could not bind parameter {ext} {param["name"]}')

    args_str = ', '.join(call_args)
    fn = (
        f'func {helper_name}(stdout: String, stderr: String, succeeded: Bool) -> {return_type} {{\n'
        f'    {receiver}.{method_name}({args_str})\n'
        f'}}'
    )
    return fn, return_type


def build_gitea_parser_adapters(
    parser_bodies: list[tuple[str, str]],
) -> tuple[str, str]:
    sig = find_method_signature(parser_bodies, 'parseGiteaStatus', 'CodeHostCLIParser')
    if sig is None:
        fail('Tivano/Core/Models/CodeHost.swift: missing CodeHostCLIParser.parseGiteaStatus')
        return '', ''

    params = sig['params']
    assert isinstance(params, list)
    return_type = str(sig['return_type'])
    receiver = 'CodeHostCLIParser' if bool(sig['is_static']) else 'CodeHostCLIParser()'

    logins_params: list[tuple[int, dict[str, object]]] = []
    whoami_params: list[tuple[int, dict[str, object]]] = []
    skipped_indices: set[int] = set()
    nil_indices: set[int] = set()

    for idx, param in enumerate(params):
        assert isinstance(param, dict)
        key = (str(param['ext']) if str(param['ext']) != '_' else str(param['name'])).lower()
        name_key = str(param['name']).lower()
        base_type = str(param['base_type'])
        if 'whoami' in key or 'whoami' in name_key or 'fallback' in key or 'fallback' in name_key:
            whoami_params.append((idx, param))
        elif base_type == 'String' and ('host' in key or 'domain' in key or 'url' in key):
            if bool(param['has_default']):
                skipped_indices.add(idx)
            elif bool(param['optional']):
                nil_indices.add(idx)
            else:
                logins_params.append((idx, param))
        else:
            logins_params.append((idx, param))

    logins_bindings = build_group_arg_bindings(
        [p for _, p in logins_params],
        stdout_expr='loginsStdout',
        stderr_expr='loginsStderr',
        succeeded_expr='loginsSucceeded',
        allow_optional_strings=False,
        method_label='CodeHostCLIParser.parseGiteaStatus (logins)',
    )
    whoami_bindings = build_group_arg_bindings(
        [p for _, p in whoami_params],
        stdout_expr='whoamiStdout',
        stderr_expr='whoamiStderr',
        succeeded_expr='whoamiSucceeded',
        allow_optional_strings=True,
        method_label='CodeHostCLIParser.parseGiteaStatus (whoami)',
    )

    index_map: dict[int, str] = {}
    for pos, (orig_idx, _) in enumerate(logins_params):
        if pos in logins_bindings:
            index_map[orig_idx] = logins_bindings[pos]
    for pos, (orig_idx, _) in enumerate(whoami_params):
        if pos in whoami_bindings:
            index_map[orig_idx] = whoami_bindings[pos]

    call_args: list[str] = []
    for idx, param in enumerate(params):
        assert isinstance(param, dict)
        ext = str(param['ext'])
        if idx in skipped_indices:
            continue
        if idx in nil_indices:
            call_args.append(format_call_arg(ext, 'nil'))
        elif idx in index_map:
            call_args.append(format_call_arg(ext, index_map[idx]))
        elif bool(param['has_default']):
            continue
        elif bool(param['optional']):
            call_args.append(format_call_arg(ext, 'nil'))
        else:
            fail(f'CodeHostCLIParser.parseGiteaStatus: could not bind parameter {ext} {param["name"]}')

    args_str = ', '.join(call_args)
    main_fn = (
        f'func callParseGiteaStatus(\n'
        f'    loginsStdout: String,\n'
        f'    loginsStderr: String,\n'
        f'    loginsSucceeded: Bool,\n'
        f'    whoamiStdout: String?,\n'
        f'    whoamiStderr: String?,\n'
        f'    whoamiSucceeded: Bool\n'
        f') -> {return_type} {{\n'
        f'    {receiver}.parseGiteaStatus({args_str})\n'
        f'}}'
    )

    if whoami_params:
        whoami_fn = (
            f'func callParseGiteaWhoamiFallback(usernameOutput: String) -> {return_type} {{\n'
            f'    callParseGiteaStatus(\n'
            f'        loginsStdout: "",\n'
            f'        loginsStderr: "",\n'
            f'        loginsSucceeded: false,\n'
            f'        whoamiStdout: usernameOutput,\n'
            f'        whoamiStderr: "",\n'
            f'        whoamiSucceeded: true\n'
            f'    )\n'
            f'}}'
        )
    else:
        whoami_sig = find_method_signature(parser_bodies, 'parseGiteaWhoami', 'CodeHostCLIParser')
        if whoami_sig is not None:
            helper_fn, _ = build_single_status_parser_adapter(
                parser_bodies, 'parseGiteaWhoami', '_callParseGiteaWhoami'
            )
            whoami_fn = (
                f'{helper_fn}\n\n'
                f'func callParseGiteaWhoamiFallback(usernameOutput: String) -> {return_type} {{\n'
                f'    _callParseGiteaWhoami(stdout: usernameOutput, stderr: "", succeeded: true)\n'
                f'}}'
            )
        else:
            whoami_fn = (
                f'func callParseGiteaWhoamiFallback(usernameOutput: String) -> {return_type} {{\n'
                f'    callParseGiteaStatus(\n'
                f'        loginsStdout: usernameOutput,\n'
                f'        loginsStderr: "",\n'
                f'        loginsSucceeded: true,\n'
                f'        whoamiStdout: nil,\n'
                f'        whoamiStderr: nil,\n'
                f'        whoamiSucceeded: false\n'
                f'    )\n'
                f'}}'
            )

    return f'{main_fn}\n\n{whoami_fn}', return_type


def find_status_enum_bodies(code: str, masked: str, return_type: str) -> list[tuple[str, str]]:
    if '.' in return_type:
        parts = return_type.split('.')
        scope_bodies = collect_type_bodies(code, masked, parts[0])
        for part in parts[1:-1]:
            nested: list[tuple[str, str]] = []
            for body_code, body_masked in scope_bodies:
                nested.extend(collect_type_bodies(body_code, body_masked, part))
            scope_bodies = nested
        target_name = parts[-1]
        found: list[tuple[str, str]] = []
        for body_code, body_masked in scope_bodies:
            found.extend(collect_type_bodies(body_code, body_masked, target_name, kinds='enum|extension'))
        if found:
            return found

    direct = collect_type_bodies(code, masked, return_type, kinds='enum|extension')
    if direct:
        return direct

    parser_bodies = collect_type_bodies(code, masked, 'CodeHostCLIParser')
    for body_code, body_masked in parser_bodies:
        nested = collect_type_bodies(body_code, body_masked, return_type, kinds='enum|extension')
        if nested:
            return nested
    return []


def build_status_extractors(code: str, masked: str, return_type: str) -> str:
    status_bodies = find_status_enum_bodies(code, masked, return_type)
    if not status_bodies:
        fail(f'Tivano/Core/Models/CodeHost.swift: could not locate enum {return_type}')

    cases = parse_enum_cases(status_bodies, return_type)
    for required_case in ('signedIn', 'expired', 'signedOut'):
        if required_case not in cases:
            fail(f'enum {return_type} in CodeHost.swift is missing case .{required_case}')

    def case_wildcard_pattern(case_name: str) -> str:
        assoc = cases[case_name]
        if assoc is None or not assoc.strip():
            return f'.{case_name}'
        elems = parse_tuple_elements(assoc)
        wildcards = ', '.join('_' for _ in elems)
        return f'.{case_name}({wildcards})'

    signed_in_assoc = cases['signedIn']
    if not signed_in_assoc:
        fail(f'enum {return_type}.signedIn must carry associated account/host payload')
        return ''

    elems = parse_tuple_elements(signed_in_assoc)
    has_host = False
    has_web_url = False

    account_expr = 'nil'
    host_expr = 'nil'
    web_url_expr = 'nil'

    if len(elems) == 1:
        _, single_type = elems[0]
        clean_single = single_type.rstrip('?').strip().split('.')[-1]
        struct_bodies = collect_type_bodies(code, masked, clean_single, kinds='struct|class|extension')
        if struct_bodies:
            props = list_instance_properties(struct_bodies)
            account_prop = next(
                (p for p in ('account', 'username', 'handle', 'login', 'user', 'email', 'displayName', 'name') if p in props),
                None,
            )
            host_prop = next(
                (p for p in ('host', 'hostname', 'domain', 'server') if p in props),
                None,
            )
            web_url_prop = next(
                (p for p in ('webURL', 'url', 'hostURL', 'serverURL', 'baseURL') if p in props),
                None,
            )
            if account_prop is None:
                fail(f'struct {clean_single} in CodeHost.swift has no recognized account/username property (found {props!r})')
            account_expr = f'optionalText(payload.{account_prop})'
            if host_prop is not None:
                has_host = True
                host_expr = f'optionalText(payload.{host_prop})'
            if web_url_prop is not None:
                has_web_url = True
                web_url_expr = f'optionalURLString(payload.{web_url_prop})'
            signed_in_body = (
                f'    if case .signedIn(let payload) = status {{\n'
                f'        return ParsedSignedIn(account: {account_expr}, host: {host_expr}, webURL: {web_url_expr})\n'
                f'    }}\n'
                f'    return nil'
            )
        else:
            account_expr = 'optionalText(v0)'
            signed_in_body = (
                f'    if case .signedIn(let v0) = status {{\n'
                f'        return ParsedSignedIn(account: {account_expr}, host: nil, webURL: nil)\n'
                f'    }}\n'
                f'    return nil'
            )
    else:
        bind_vars = ', '.join(f'let v{idx}' for idx in range(len(elems)))
        account_idx: int | None = None
        host_idx: int | None = None
        web_url_idx: int | None = None
        remaining_strings: list[int] = []
        remaining_urls: list[int] = []

        for idx, (label, type_str) in enumerate(elems):
            lower_label = (label or '').lower()
            base_type = type_str.rstrip('?').strip()
            if lower_label in ('account', 'username', 'handle', 'login', 'user', 'email', 'displayname', 'name'):
                account_idx = idx
            elif lower_label in ('host', 'hostname', 'domain', 'server'):
                host_idx = idx
            elif lower_label in ('weburl', 'url', 'hosturl', 'serverurl', 'baseurl'):
                web_url_idx = idx
            elif base_type == 'URL':
                remaining_urls.append(idx)
            elif base_type == 'String':
                remaining_strings.append(idx)

        if account_idx is None and remaining_strings:
            account_idx = remaining_strings.pop(0)
        if host_idx is None and remaining_strings:
            host_idx = remaining_strings.pop(0)
        if web_url_idx is None and remaining_urls:
            web_url_idx = remaining_urls.pop(0)

        if account_idx is None:
            fail(f'enum {return_type}.signedIn({signed_in_assoc}) has no recognized account field')
        account_expr = f'optionalText(v{account_idx})'
        if host_idx is not None:
            has_host = True
            host_expr = f'optionalText(v{host_idx})'
        if web_url_idx is not None:
            has_web_url = True
            web_url_expr = f'optionalURLString(v{web_url_idx})'

        signed_in_body = (
            f'    if case .signedIn({bind_vars}) = status {{\n'
            f'        return ParsedSignedIn(account: {account_expr}, host: {host_expr}, webURL: {web_url_expr})\n'
            f'    }}\n'
            f'    return nil'
        )

    expired_pattern = case_wildcard_pattern('expired')
    signed_out_pattern = case_wildcard_pattern('signedOut')

    return '\n\n'.join([
        f'let signedInHasHost = {"true" if has_host else "false"}',
        f'let signedInHasWebURL = {"true" if has_web_url else "false"}',
        f'func extractSignedIn(_ status: {return_type}) -> ParsedSignedIn? {{\n{signed_in_body}\n}}',
        f'func isExpired(_ status: {return_type}) -> Bool {{\n    if case {expired_pattern} = status {{ return true }}\n    return false\n}}',
        f'func isSignedOut(_ status: {return_type}) -> Bool {{\n    if case {signed_out_pattern} = status {{ return true }}\n    return false\n}}',
    ])


def build_swift_harness(model_source: str) -> str:
    code, masked = strip_comments_and_mask_strings(model_source)

    id_bodies = collect_type_bodies(code, masked, 'CodeHostID')
    if not id_bodies:
        fail('Tivano/Core/Models/CodeHost.swift: missing enum CodeHostID')

    id_cases = parse_enum_cases(id_bodies, 'CodeHostID')
    for required_host in ('github', 'cursorOrigin', 'gitlab', 'gitea'):
        if required_host not in id_cases:
            fail(f'Tivano/Core/Models/CodeHost.swift: enum CodeHostID missing case .{required_host}')

    for required_prop in ('displayName', 'cliTool', 'iconAssetName', 'defaultWebURL', 'installCommand', 'installDocsURL'):
        if find_property_decl(id_bodies, required_prop) is None:
            fail(f'Tivano/Core/Models/CodeHost.swift: enum CodeHostID missing property {required_prop}')

    if find_method_signature(id_bodies, 'normalizedHost', 'CodeHostID') is None:
        fail('Tivano/Core/Models/CodeHost.swift: enum CodeHostID missing static func normalizedHost(_:)')

    login_adapter, _ = build_command_adapter(id_bodies, 'loginCommand', 'callLoginCommand')
    logout_adapter, logout_accepts_host = build_command_adapter(
        id_bodies, 'logoutCommandPreview', 'callLogoutCommandPreview'
    )

    parser_bodies = collect_type_bodies(code, masked, 'CodeHostCLIParser')
    if not parser_bodies:
        fail('Tivano/Core/Models/CodeHost.swift: missing CodeHostCLIParser')

    origin_adapter, origin_return = build_single_status_parser_adapter(
        parser_bodies, 'parseOriginStatus', 'callParseOriginStatus'
    )
    gitlab_adapter, gitlab_return = build_single_status_parser_adapter(
        parser_bodies, 'parseGitLabStatus', 'callParseGitLabStatus'
    )
    gitea_adapter, gitea_return = build_gitea_parser_adapters(parser_bodies)

    if len({origin_return, gitlab_return, gitea_return}) != 1:
        fail(
            'CodeHostCLIParser status parsers must share one return type, got '
            f'origin={origin_return!r}, gitlab={gitlab_return!r}, gitea={gitea_return!r}'
        )

    extractors = build_status_extractors(code, masked, origin_return)

    adapters = '\n\n'.join([
        f'let logoutPreviewAcceptsHost = {"true" if logout_accepts_host else "false"}',
        login_adapter,
        logout_adapter,
        origin_adapter,
        gitlab_adapter,
        gitea_adapter,
        extractors,
    ])
    return MAIN_SWIFT_TEMPLATE.replace('__ADAPTERS__', adapters)


def check_svg_assets() -> None:
    for imageset_name, svg_name in REQUIRED_SVG_ASSETS:
        imageset_dir = ASSETS_ROOT / imageset_name
        if not imageset_dir.is_dir():
            fail(f'missing imageset directory: {imageset_dir.relative_to(ROOT)}')

        contents_path = imageset_dir / 'Contents.json'
        if not contents_path.is_file():
            fail(f'missing Contents.json: {contents_path.relative_to(ROOT)}')
        try:
            contents = json.loads(contents_path.read_text(encoding='utf-8'))
        except (OSError, json.JSONDecodeError) as exc:
            fail(f'invalid JSON in {contents_path.relative_to(ROOT)}: {exc}')
        if not isinstance(contents, dict):
            fail(f'expected JSON object in {contents_path.relative_to(ROOT)}')

        images = contents.get('images')
        if not isinstance(images, list) or not images:
            fail(f'expected non-empty images list in {contents_path.relative_to(ROOT)}')
        filenames = [
            entry.get('filename')
            for entry in images
            if isinstance(entry, dict) and isinstance(entry.get('filename'), str)
        ]
        if svg_name not in filenames:
            fail(f'{contents_path.relative_to(ROOT)} must reference {svg_name!r}, got {filenames!r}')

        properties = contents.get('properties')
        if not isinstance(properties, dict) or properties.get('template-rendering-intent') != 'template':
            fail(
                f'{contents_path.relative_to(ROOT)} must set '
                'properties["template-rendering-intent"] = "template"'
            )

        svg_path = imageset_dir / svg_name
        if not svg_path.is_file():
            fail(f'missing SVG file: {svg_path.relative_to(ROOT)}')
        svg_text = svg_path.read_text(encoding='utf-8').strip()
        if not svg_text:
            fail(f'empty SVG file: {svg_path.relative_to(ROOT)}')
        try:
            root = ET.fromstring(svg_text)
        except ET.ParseError as exc:
            fail(f'invalid SVG XML in {svg_path.relative_to(ROOT)}: {exc}')
        local_tag = root.tag.split('}')[-1].lower()
        if local_tag != 'svg':
            fail(f'expected <svg> root element in {svg_path.relative_to(ROOT)}, got <{root.tag}>')
        has_bounds = bool(root.attrib.get('viewBox') or (root.attrib.get('width') and root.attrib.get('height')))
        if not has_bounds:
            fail(f'SVG {svg_path.relative_to(ROOT)} must declare viewBox or width/height')
        has_drawing = any(
            elem.tag.split('}')[-1].lower() in SVG_DRAWING_TAGS
            for elem in root.iter()
        )
        if not has_drawing:
            fail(f'SVG {svg_path.relative_to(ROOT)} contains no drawing elements')

    print('PASS CodeHost template SVG assets (codehost-origin, codehost-gitea)')


def check_connections_settings_page() -> None:
    if not CONNECTIONS_SETTINGS.is_file():
        fail(f'missing source file: {CONNECTIONS_SETTINGS.relative_to(ROOT)}')
    source = CONNECTIONS_SETTINGS.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(source)

    found_code_hosts_filter = False
    for match in re.finditer(r'\bshows\s*\(', masked):
        open_paren = match.end() - 1
        close_paren = find_matching_delim(
            masked, open_paren, '(', ')', 'ConnectionsSettingsPage shows(...)'
        )
        call_code = code[open_paren + 1:close_paren]
        literals = re.findall(r'"((?:\\.|[^"\\])*)"', call_code)
        lowered = [lit.lower() for lit in literals]
        if any('code hosts' in lit for lit in lowered):
            found_code_hosts_filter = True
            if not any('gitlab' in lit for lit in lowered):
                fail('ConnectionsSettingsPage.swift Code hosts shows(...) filter is missing GitLab')
            if not any('gitea' in lit for lit in lowered):
                fail('ConnectionsSettingsPage.swift Code hosts shows(...) filter is missing Gitea')
            break

    if not found_code_hosts_filter:
        fail('ConnectionsSettingsPage.swift is missing shows([...]) filter for Code hosts')

    if not re.search(r'\bCodeHostsSection\s*\(', masked):
        fail('ConnectionsSettingsPage.swift must render CodeHostsSection()')

    print('PASS ConnectionsSettingsPage Code hosts filter and CodeHostsSection() wiring')


def check_code_hosts_section() -> None:
    if not CODE_HOSTS_SECTION.is_file():
        fail(f'missing source file: {CODE_HOSTS_SECTION.relative_to(ROOT)}')
    source = CODE_HOSTS_SECTION.read_text(encoding='utf-8')
    _, masked = strip_comments_and_mask_strings(source)

    if not re.search(r'\bsignOutCLI\b', masked):
        fail('CodeHostsSection.swift is missing signOutCLI wiring')
    has_inline_confirm = (
        bool(re.search(r'\bconfirmSignOut\b', masked))
        and bool(re.search(r'role\s*:\s*\.destructive\b', masked))
        and bool(re.search(r'\blogoutCommandPreview\b', masked))
    )
    has_modal_confirm = bool(re.search(r'\.\s*(?:confirmationDialog|alert)\s*\(', masked))
    if not (has_inline_confirm or has_modal_confirm):
        fail('CodeHostsSection.swift is missing sign-out confirmation (inline confirmSignOut panel or confirmation dialog)')
    if not re.search(r'\.\s*anchoredPopover\s*\(', masked):
        fail('CodeHostsSection.swift must use anchoredPopover for the host actions menu')
    if re.search(r'\.\s*popover\s*\(', masked):
        fail('CodeHostsSection.swift must not use raw SwiftUI .popover; use anchoredPopover')

    print('PASS CodeHostsSection sign-out confirmation, signOutCLI, and anchoredPopover wiring')


def extract_switch_case_branches(code: str, masked: str) -> dict[str, list[str]]:
    """Map `.caseName` -> list of case body code slices across switch blocks."""
    branches: dict[str, list[str]] = {}
    for sw in re.finditer(r'\bswitch\b[^{]*\{', masked):
        open_brace = sw.end() - 1
        close_brace = find_matching_delim(masked, open_brace, '{', '}', 'CodeHostCLI switch')
        inner_code = code[open_brace + 1:close_brace]
        inner_mask = masked[open_brace + 1:close_brace]
        top_code, top_mask = top_level_slice(inner_code, inner_mask)

        headers = list(re.finditer(r'(?m)^[ \t]*(?:case\b[^:\n]+:|default\s*:)', top_mask))
        for idx, header in enumerate(headers):
            body_start = header.end()
            body_end = headers[idx + 1].start() if idx + 1 < len(headers) else len(inner_code)
            body_code = inner_code[body_start:body_end]
            header_text = top_code[header.start():header.end()]
            for case_token in re.findall(r'\.([A-Za-z_][A-Za-z0-9_]*)', header_text):
                branches.setdefault(case_token, []).append(body_code)
    return branches


def extract_function_bodies(code: str, masked: str) -> list[tuple[str, str]]:
    """Return list of (func_name, body_code) for every func declaration."""
    functions: list[tuple[str, str]] = []
    for match in re.finditer(r'\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>\s*)?\(', masked):
        name = match.group(1)
        open_paren = match.end() - 1
        close_paren = find_matching_delim(masked, open_paren, '(', ')', f'CodeHostCLI func {name}(...)')
        brace_pos = masked.find('{', close_paren + 1)
        if brace_pos < 0:
            continue
        close_brace = find_matching_delim(masked, brace_pos, '{', '}', f'CodeHostCLI func {name} body')
        functions.append((name, code[match.start():close_brace + 1]))
    return functions


def check_code_host_cli() -> None:
    if not CODE_HOST_CLI.is_file():
        fail(f'missing source file: {CODE_HOST_CLI.relative_to(ROOT)}')
    source = CODE_HOST_CLI.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(source)

    if not re.search(r'\bShell\s*\.\s*run\s*\(', masked):
        fail('CodeHostCLI.swift must invoke CLI commands via Shell.run(...)')

    branches = extract_switch_case_branches(code, masked)
    functions = extract_function_bodies(code, masked)

    def has_direct_run(tool: str, args_regex: str) -> bool:
        pattern = rf'Shell\s*\.\s*run\s*\([^;}}]*?"{re.escape(tool)}"[^;}}]*?{args_regex}'
        return bool(re.search(pattern, code, re.S))

    def has_function_logout(tool: str, case_name: str, args_regex: str, forbidden_regex: str | None = None) -> bool:
        tool_marker = rf'(?:"{re.escape(tool)}"|\.{re.escape(case_name)}\b)'
        for _, body in functions:
            if not re.search(r'\bShell\s*\.\s*run\s*\(', body):
                continue
            if re.search(tool_marker, body) and re.search(args_regex, body, re.S):
                if forbidden_regex and re.search(forbidden_regex, body, re.S):
                    continue
                return True
        return False

    def has_case_logout(case_name: str, args_regex: str, forbidden_regex: str | None = None) -> bool:
        for body in branches.get(case_name, ()):
            if re.search(args_regex, body, re.S):
                if forbidden_regex and re.search(forbidden_regex, body, re.S):
                    continue
                return True
        return False

    uses_cli_tool = bool(re.search(r'\.\s*cliTool\b', masked))

    origin_ok = (
        has_direct_run('origin', r'"auth"\s*,\s*"logout"')
        or has_function_logout('origin', 'cursorOrigin', r'"auth"\s*,\s*"logout"')
        or (
            has_case_logout('cursorOrigin', r'"auth"\s*,\s*"logout"')
            and (uses_cli_tool or '"origin"' in code)
        )
        or bool(re.search(r'"origin\s+auth\s+logout"', code))
    )
    if not origin_ok:
        fail('CodeHostCLI.swift must invoke `origin auth logout`')

    gitlab_ok = (
        has_direct_run('glab', r'"auth"\s*,\s*"logout"')
        or has_function_logout('glab', 'gitlab', r'"auth"\s*,\s*"logout"')
        or (
            has_case_logout('gitlab', r'"auth"\s*,\s*"logout"')
            and (uses_cli_tool or '"glab"' in code)
        )
        or bool(re.search(r'"glab\s+auth\s+logout"', code))
    )
    if not gitlab_ok:
        fail('CodeHostCLI.swift must invoke `glab auth logout`')

    gitea_ok = (
        has_direct_run('tea', r'"logout"')
        or has_function_logout('tea', 'gitea', r'"logout"', forbidden_regex=r'"auth"\s*,\s*"logout"')
        or (
            has_case_logout('gitea', r'"logout"', forbidden_regex=r'"auth"\s*,\s*"logout"')
            and (uses_cli_tool or '"tea"' in code)
        )
        or bool(re.search(r'"tea\s+logout"', code))
    )
    if not gitea_ok:
        fail('CodeHostCLI.swift must invoke `tea logout`')

    print('PASS CodeHostCLI logout invocations (origin auth logout, glab auth logout, tea logout)')


def check_review_regressions() -> None:
    gh_conn = GITHUB_CONNECTION.read_text(encoding='utf-8')
    if 'GitHubCredentials.remove()' not in gh_conn or 'lookupCLIToken()' not in gh_conn:
        fail('GitHubConnection.swift must clear stored Keychain token on CLI switch and use lookupCLIToken()')
    gh_api = GITHUB_API.read_text(encoding='utf-8')
    if 'enum CLITokenLookup' not in gh_api or 'case unavailable' not in gh_api:
        fail('GitHubAPI.swift must expose CLITokenLookup distinguishing signedOut from unavailable')
    git_src = GIT_SERVICE.read_text(encoding='utf-8')
    if 'CodeHostID.resolveForge' not in git_src or 'CodeHostCLI.resolveConfiguredHosts' not in git_src:
        fail('Git.swift forge() must resolve configured self-hosted CLI hosts via CodeHostID.resolveForge')
    section_src = CODE_HOSTS_SECTION.read_text(encoding='utf-8')
    if 'Enter a valid hostname or URL.' not in section_src:
        fail('CodeHostsSection.swift must display an inline validation error for invalid custom host input')
    print('PASS GitHub CLI switch/transient-failure guards, self-hosted forge resolution, and host validation')


def compile_and_run_swift_checks() -> None:
    for required_file in (CODE_HOST_MODEL, MERGE_REQUEST_LINK, TEXT_SUPPORT):
        if not required_file.is_file():
            fail(f'missing required source file: {required_file.relative_to(ROOT)}')

    model_source = CODE_HOST_MODEL.read_text(encoding='utf-8')
    main_swift = build_swift_harness(model_source)

    try:
        swiftc = subprocess.check_output(['xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')
        return

    arch = platform.machine().strip() or 'arm64'

    with tempfile.TemporaryDirectory(prefix='tivano-code-hosts-checks-') as temp:
        directory = Path(temp)
        shims_path = directory / 'Shims.swift'
        main_path = directory / 'main.swift'
        binary = directory / 'code-hosts-checks'
        shims_path.write_text(SHIMS_SWIFT, encoding='utf-8')
        main_path.write_text(main_swift, encoding='utf-8')

        compile_cmd = [
            swiftc,
            '-swift-version', '6',
            '-sdk', sdk,
            '-target', f'{arch}-apple-macosx15.0',
            '-j', '4',
            '-module-cache-path', str(directory / 'ModuleCache'),
            str(CODE_HOST_MODEL),
            str(MERGE_REQUEST_LINK),
            str(TEXT_SUPPORT),
            str(shims_path),
            str(main_path),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail}')

        run = subprocess.run([str(binary)], cwd=directory, capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end='')
        if run.stderr:
            print(run.stderr, end='', file=sys.stderr)
        if run.returncode != 0:
            fail(f'compiled code-hosts-checks exited with status {run.returncode}')


def main() -> int:
    if sys.flags.optimize:
        fail('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')

    check_svg_assets()
    check_connections_settings_page()
    check_code_hosts_section()
    check_code_host_cli()
    check_review_regressions()
    compile_and_run_swift_checks()
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
