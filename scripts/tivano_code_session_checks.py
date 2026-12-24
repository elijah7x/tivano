#!/usr/bin/env python3
"""Compile extracted Tivano Code / Pi session code against in-memory fake peers.

No provider, process, socket, user configuration, or user data is opened. Only
the Swift compiler and the resulting isolated fixture executable are launched.
Run this from the lead checkout; heads do not execute it.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROVIDERS = ROOT / "Tivano/Services/Providers"
TIVANO_CODE_SESSION = "Tivano/Services/Providers/TivanoCode/TivanoCodeSession.swift"


def declaration(path: Path, marker: str) -> str:
    source = path.read_text()
    count = source.count(marker)
    if count != 1:
        raise ValueError(f"{path}: marker {marker!r} found {count} times, expected 1")
    start = source.index(marker)
    opening = source.index("{", start)
    depth, end = 1, opening + 1
    length = len(source)
    while depth and end < length:
        char = source[end]
        if char == "/" and end + 1 < length:
            nxt = source[end + 1]
            if nxt == "/":
                newline = source.find("\n", end)
                end = length if newline == -1 else newline + 1
                continue
            if nxt == "*":
                comment_depth = 1
                end += 2
                while end < length and comment_depth:
                    if source.startswith("/*", end):
                        comment_depth += 1
                        end += 2
                    elif source.startswith("*/", end):
                        comment_depth -= 1
                        end += 2
                    else:
                        end += 1
                continue
        if char == '"':
            if source.startswith('"""', end):
                end += 3
                while end < length and not source.startswith('"""', end):
                    end += 2 if source[end] == "\\" else 1
                end += 3
                continue
            end += 1
            while end < length:
                if source[end] == "\\":
                    end += 2
                    continue
                if source[end] == '"':
                    end += 1
                    break
                if source[end] == "\n":
                    break
                end += 1
            continue
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                end += 1
                break
        end += 1
    if depth:
        raise ValueError(f"Unterminated declaration: {path}: {marker}")
    # Access control is the only change to extracted declarations.
    return source[start:end].replace("private ", "")


def unique_declaration(path: Path, marker: str) -> str:
    return declaration(path, marker)


def strip_imports(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.startswith("import "))


# file, extraction marker. Each marker must occur exactly once; declarations are
# extracted with balanced braces and only `private ` stripped.
EXTRACTIONS = {
    "pi_session_runtime": [
        ("Tivano/Services/Providers/PiRPCSession.swift", "    private func handle(_ message: JSONValue)"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    private func handleUpdate(_ message: JSONValue)"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    private func handleMessageEnd(_ message: JSONValue)"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    private func handleToolStart(_ message: JSONValue)"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    private func handleToolEnd(_ message: JSONValue)"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    private func handleExtensionUI(_ message: JSONValue)"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    static func unifiedDiff("),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    var isRunning: Bool {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    var workingDirectory: String {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    var busyTurnError: String {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func send(_ input: TurnInput) async throws {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func promptImages(for input: TurnInput) -> [Attachment] {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func continuePreparation(_ id: UUID) -> Bool {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func stop() {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func finishTurn() {"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func isHiddenToolCall("),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func willStartTool("),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    func consumeHiddenToolEnd("),
        ("Tivano/Services/Providers/PiRPCSession.swift",
         "    func answerQuestion(_ requestID: String, answers: [String: [String]], written: [String: String]"),
        ("Tivano/Services/Providers/PiRPCSession.swift", "    var isGuardingBuiltInTool: Bool {"),
    ],
    "pi_session": [
        ("Tivano/Services/Providers/PiSession.swift", "    override func reportUpdateUsage("),
        ("Tivano/Services/Providers/PiSession.swift", "    override func didFinishAssistantMessage("),
        ("Tivano/Services/Providers/PiSession.swift", "    override func editDiff("),
        ("Tivano/Services/Providers/PiSession.swift", "    static func combinedDiff("),
        ("Tivano/Services/Providers/PiSession.swift", "    override func describeTool("),
        ("Tivano/Services/Providers/PiSession.swift", "    override func formatToolOutput("),
        ("Tivano/Services/Providers/PiSession.swift", "    override func handleUnmatchedResponse("),
        ("Tivano/Services/Providers/PiSession.swift", "    override func handleProviderEvent("),
    ],
    "tivano_code_session": [
        (TIVANO_CODE_SESSION, "    nonisolated static var sessionsDirectory: URL {"),
        (TIVANO_CODE_SESSION, "    nonisolated static func sessionFile(for id: String) -> URL {"),
        (TIVANO_CODE_SESSION, "    nonisolated static func isSessionID(_ id: String) -> Bool {"),
        (TIVANO_CODE_SESSION, "    nonisolated static func deleteSessionFiles("),
        (TIVANO_CODE_SESSION, "    override init(configuration: SessionConfiguration) {"),
        (TIVANO_CODE_SESSION, "    private var sessionFileURL: URL? {"),
        (TIVANO_CODE_SESSION, "    override func completeStartup("),
        (TIVANO_CODE_SESSION, "    override func prepareTurn("),
        (TIVANO_CODE_SESSION, "    override func makePromptFields("),
        (TIVANO_CODE_SESSION, "    override func promptImages("),
        (TIVANO_CODE_SESSION, "    override func nextRequestID() -> String {"),
        (TIVANO_CODE_SESSION, "    override func stop() {"),
        (TIVANO_CODE_SESSION, "    override func willFinishTurn() {"),
        (TIVANO_CODE_SESSION, "    override func willReportTurnError("),
        (TIVANO_CODE_SESSION, "    private func uploadVideos("),
        (TIVANO_CODE_SESSION, "    private func removeTurnVideos() {"),
        (TIVANO_CODE_SESSION, "    private func withFriendlyError("),
        (TIVANO_CODE_SESSION, "    override func handleUnmatchedResponse("),
        (TIVANO_CODE_SESSION, "    override func handleProviderEvent("),
        (TIVANO_CODE_SESSION, "    override func reportUpdateUsage("),
        (TIVANO_CODE_SESSION, "    override func isHiddenToolCall("),
        (TIVANO_CODE_SESSION, "    override func willStartTool("),
        (TIVANO_CODE_SESSION, "    override func consumeHiddenToolEnd("),
        (TIVANO_CODE_SESSION, "    override func didFinishAssistantMessage("),
        (TIVANO_CODE_SESSION, "    private func gate(finalReport: Bool) -> JSONValue {"),
        (TIVANO_CODE_SESSION, "    private var systemPromptAddition: String {"),
        (TIVANO_CODE_SESSION, "    private static var hydraBudget: JSONValue {"),
        (TIVANO_CODE_SESSION, "    private func applyRuntimeState("),
        (TIVANO_CODE_SESSION, "    private func loadMCPTools()"),
        (TIVANO_CODE_SESSION, "    private var activeEndpoints: [BYOKEndpoint] {"),
        (TIVANO_CODE_SESSION, "    private func resolveModel("),
        (TIVANO_CODE_SESSION, "    private func resolveAPIKey("),
        (TIVANO_CODE_SESSION, "    private func validateCredentials("),
        (TIVANO_CODE_SESSION, "    func rollback(to "),
        (TIVANO_CODE_SESSION, "func rollback(removing "),
    ],
    "gemini_files": [
        ("Tivano/Services/Providers/TivanoCode/GeminiFiles.swift", "    nonisolated static func isGoogleGeminiEndpoint("),
        ("Tivano/Services/Providers/TivanoCode/GeminiFiles.swift", "    nonisolated static func isMultimodalGeminiModel("),
        ("Tivano/Services/Providers/TivanoCode/GeminiFiles.swift", "    nonisolated static func supportsNativeVideo("),
        ("Tivano/Services/Providers/TivanoCode/GeminiFiles.swift", "    nonisolated static func apiRootComponents("),
        ("Tivano/Services/Providers/TivanoCode/GeminiFiles.swift", "    nonisolated static func apiBaseURL("),
    ],
    "channel": [
        ("Tivano/Services/Providers/TivanoCode/TivanoCodeRuntimeHost.swift",
         "final class TivanoCodeRuntimeChannel: RPCChannel {"),
    ],
    "models": [
        ("Tivano/Services/Providers/TivanoCode/TivanoCodePiModels.swift", "enum TivanoCodePiModels {"),
        ("Tivano/Services/Providers/TivanoCode/WireModelList.swift", "enum WireURL {"),
    ],
    "shared": [
        ("Tivano/Services/Providers/ProviderSession.swift", "enum ToolTitles {"),
        ("Tivano/Services/Providers/ProviderSession.swift", "enum ToolText {"),
        ("Tivano/Core/Models/Timeline.swift", "struct FileEdit: Codable, Hashable, Sendable {"),
        ("Tivano/Core/Models/Timeline.swift", "struct ToolCall: Codable, Hashable, Sendable {"),
        ("Tivano/Core/Models/Timeline.swift", "struct ContextUsage: Codable, Hashable, Sendable {"),
        ("Tivano/Core/Models/TokenSpend.swift", "extension Int {"),
        ("Tivano/Core/Models/Timeline.swift", "struct TodoStep: Codable, Hashable, Sendable {"),
        ("Tivano/Core/Models/Requests.swift", "struct ApprovalRequest: Identifiable, Sendable {"),
        ("Tivano/Core/Models/Requests.swift", "struct QuestionRequest: Identifiable, Sendable {"),
        ("Tivano/Services/Providers/ProviderSession.swift", "struct ToolUpdate: Sendable {"),
        ("Tivano/Services/Providers/SessionSupport.swift", "struct StreamedTextTracker {"),
        ("Tivano/Core/Support/RPCChannel.swift", "protocol RPCChannel: AnyObject, Sendable {"),
        ("Tivano/Services/Providers/TivanoCode/GeminiFiles.swift", "struct GeminiUploadedFile: Sendable, Hashable {"),
    ],
}

# Whole dependency files included verbatim (imports stripped; the fixture header
# imports Foundation/CoreFoundation/Synchronization once).
SOURCE_FILES = (
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Services/Providers/UsageLimitSignal.swift",
)


def extract(group: str) -> str:
    return "\n".join(
        unique_declaration(ROOT / relative, marker)
        for relative, marker in EXTRACTIONS[group]
    ) + "\n"


def build_source() -> str:
    swift = "import Foundation\nimport CoreFoundation\nimport Synchronization\nimport Darwin\n\n"
    for relative in SOURCE_FILES:
        swift += strip_imports((ROOT / relative).read_text()) + "\n\n"

    swift += r'''
extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum AppText {
    static func localized(_ key: String) -> String { key }
}

enum ProviderKind {
    case tivanoCode
}

enum RuntimeMode: String, Sendable {
    case supervised, autoAcceptEdits, auto, fullAccess
}

enum InteractionMode: String, Sendable {
    case build, plan
}

enum TurnStatus: Equatable, Sendable {
    case completed, interrupted, failed
}

struct Notice: Sendable {
    enum Level: Equatable, Sendable { case info, warning, error }
    var level: Level
    var message: String
}

struct TokenSpend {
    var provider: ProviderKind
    var totalTokens: Int
    var inputTokens: Int? = nil
    var outputTokens: Int? = nil
    var cachedInputTokens: Int? = nil
    var model: String? = nil
}

enum ProviderEvent {
    case sessionReady(sessionID: String)
    case turnStarted(providerTurnID: String?)
    case contextUsageCleared
    case messageDelta(id: String, text: String)
    case reasoningDelta(id: String, text: String)
    case reasoningCompleted(id: String, text: String)
    case messageCompleted(id: String, text: String)
    case toolStarted(id: String, call: ToolCall)
    case toolOutput(id: String, text: String)
    case toolUpdated(id: String, update: ToolUpdate)
    case notice(Notice)
    case usage(ContextUsage)
    case tokenSpend(TokenSpend)
    case usageLimit(resetsAt: Date?)
    case turnCompleted(status: TurnStatus, error: String?)
    case planCompleted(id: String, markdown: String)
    case todos([TodoStep])
    case question(QuestionRequest)
    case requestResolved(id: String)
}

final class ImageEncodeLog: @unchecked Sendable {
    static let shared = ImageEncodeLog()
    private let batches = Mutex<[[String]]>([])

    func reset() { batches.withLock { $0.removeAll() } }
    func record(_ names: [String]) { batches.withLock { $0.append(names) } }
    var encodedBatches: [[String]] { batches.withLock { $0 } }
}

struct Attachment: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var path: String
    var mimeType: String

    var url: URL { URL(fileURLWithPath: path) }
    var isImage: Bool { mimeType.hasPrefix("image/") }

    static func base64Images(_ images: [Attachment]) async -> [(image: Attachment, base64: String)] {
        let usable = images.filter(\.isImage)
        ImageEncodeLog.shared.record(usable.map(\.name))
        return usable.map { ($0, Data($0.name.utf8).base64EncodedString()) }
    }
}

struct TurnInput: Sendable {
    var text: String = "fixture"
    var images: [Attachment] = []
    var videos: [Attachment] = []
    var model: String?
    var effort: String?
    var fastMode = false
    var runtimeMode: RuntimeMode = .supervised
    var interactionMode: InteractionMode = .build
    var isFinalReport = false
}

struct TranscriptMessage: Sendable {
    enum Role: Sendable { case user, assistant }
    var role: Role
    var text: String
}

struct HydraLaunch: Sendable {}

struct ModelOption: Sendable {}

struct WorkspaceCoordinatorLaunch: Hashable, Sendable {
    var workspaceID = UUID()
    var prompt = ""
    var endpoint = URL(fileURLWithPath: "/")
    var token = ""
}

enum WorkspaceToolCatalog { static var runtimeToolsList: [JSONValue] { [] } }
struct WorkspaceToolReply { var text: String; var isError: Bool }
final class WorkspaceToolServer: Sendable {
    static let shared = WorkspaceToolServer()
    func call(workspaceID: UUID, name: String, arguments: JSONValue) async -> WorkspaceToolReply { .init(text: "", isError: true) }
}

struct SessionConfiguration {
    var coordinator: WorkspaceCoordinatorLaunch? = nil
    var provider: ProviderKind = .tivanoCode
    var executable: URL?
    var workingDirectory: URL = URL(fileURLWithPath: "/work")
    var environment: [String: String] = [:]
    var resumeID: String?
    var resumeAt: String?
    var forkSession = false
    var model: String?
    var effort: String?
    var fastMode = false
    var runtimeMode: RuntimeMode = .supervised
    var interactionMode: InteractionMode = .build
    var hydra: HydraLaunch?
    var transcript: [TranscriptMessage] = []
    var isHydraHead = false
    var appendSystemPrompt: String? = nil
    var additionalDirectories: [String] = []
    var readOnlyFiles: [String] = []
    var isEphemeral = false
    var byokEndpoints: [BYOKEndpoint] = []
    var modelCatalog: [ModelOption] = []
    var byokKeyResolver: (@Sendable (BYOKEndpoint) -> String)? = nil
    var attachesMCPServers = false
    var deniesShell = false
}

enum ProviderError: Error, LocalizedError {
    case notInstalled(ProviderKind)
    case notRunning
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "not installed"
        case .notRunning: "not running"
        case .failed(let message): message
        }
    }
}

struct PendingReplies {
    func resolve(_ id: String, _ message: JSONValue) -> Bool { false }
    func resolveAll(_ value: JSONValue) {}
}

struct EditSnapshots {
    private var contents: [String: String] = [:]
    mutating func capture(_ id: String, path: String) {}
    mutating func discard(_ id: String) { contents.removeValue(forKey: id) }
    mutating func removeAll() { contents.removeAll() }
    func text(_ id: String) -> String { contents[id] ?? "" }
}

struct CheckFailure: Error, CustomStringConvertible {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var description: String { reason }
}

final class StdioProcess: @unchecked Sendable {
    var isRunning = true
    var errorTail = "shared runtime diagnostics"
    var rejectWrites = false
    var written: [Data] = []
    func tryWrite(_ data: Data, completion: ((Bool) -> Void)? = nil) -> Bool {
        if rejectWrites {
            completion?(false)
            return false
        }
        written.append(data)
        completion?(true)
        return true
    }
}

final class CloseCounter: @unchecked Sendable {
    var count = 0
}

final class BoolLog: @unchecked Sendable {
    var values: [Bool] = []
}

final class FixtureChannel: RPCChannel, @unchecked Sendable {
    typealias Messages = AsyncStream<JSONValue>
    let messages: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation
    private struct State: Sendable {
        var running = true
        var written: [JSONValue] = []
        var failsSends = false
    }
    private let state = Mutex(State())

    init() {
        let stream = AsyncStream.makeStream(of: JSONValue.self)
        messages = stream.stream
        continuation = stream.continuation
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var errorTail: String { "" }
    var written: [JSONValue] { state.withLock { $0.written } }
    func failSends(_ fails: Bool) { state.withLock { $0.failsSends = fails } }

    func send(_ message: JSONValue, completion: ((Bool) -> Void)?) {
        if state.withLock({ $0.failsSends }) { completion?(false); return }
        state.withLock { $0.written.append(message) }
        completion?(true)
    }

    func write(_ data: Data, completion: ((Bool) -> Void)?) {
        if let value = JSONValue.parse(data) {
            state.withLock { $0.written.append(value) }
        }
        completion?(true)
    }

    func terminate() {
        state.withLock { $0.running = false }
        continuation.finish()
    }

    func waitForExit() async -> Int32 { 0 }
}

enum TivanoCodeRuntimeHost {
    nonisolated static var executableURL: URL? { nil }
    nonisolated static var isAvailable: Bool { true }
    nonisolated static var storageDirectory: URL {
        let root = ProcessInfo.processInfo.environment["TIVANO_CHECK_STORAGE_ROOT"] ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: root, isDirectory: true)
    }
}

enum LoginEnvironment {
    nonisolated static let current: [String: String] = [:]
}

struct HydraBudget {
    static let pacingTools = 1
    static let wrapUpTools = 1
    static let maxTools = 1
    static let wrapUpSeconds: TimeInterval = 1
    static let maxSeconds: TimeInterval = 1
    static let pacingNote = ""
    static let wrapUpNote = ""
    static let v2ReportTrailer = ""
    static let finalNote = ""
}

enum HydraPrompts {
    static func fallbackPolicy(_ launch: HydraLaunch) -> String { "hydra-policy" }
}

enum AntiSlopPolicy {
    static let instructions = "anti-slop"
}

enum BYOKCatalog {
    nonisolated static func friendlyError(endpoint: BYOKEndpoint, runtimeError: String) -> String {
        "FRIENDLY[\(endpoint.id)] \(runtimeError)"
    }

    nonisolated static func friendlyError(endpoint: BYOKEndpoint, error: Error) -> String {
        "FRIENDLY[\(endpoint.id)] \(error.localizedDescription)"
    }

    nonisolated static func defaultEndpoints() -> [BYOKEndpoint] { [] }

    nonisolated static func resolveModel(
        ref rawRef: String?,
        endpoints: [BYOKEndpoint],
        catalog: [ModelOption],
        keyResolver: (BYOKEndpoint) -> String
    ) -> (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef)? {
        if let rawRef, let parsed = BYOKModelRef.parse(rawRef),
           let endpoint = endpoints.first(where: { $0.isEnabled && $0.id == parsed.endpointID }),
           let spec = endpoint.models.first(where: { $0.id == parsed.modelID }) {
            return (endpoint: endpoint, spec: spec, ref: parsed)
        }
        guard let endpoint = endpoints.first(where: { $0.isEnabled }),
              let spec = endpoint.models.first else { return nil }
        return (endpoint: endpoint, spec: spec, ref: BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
    }
}

actor MCPHub {
    static let shared = MCPHub()

    struct Tool: Sendable, Hashable {
        var server: String
        var name: String
        var description: String
        var inputSchema: JSONValue
        var callName: String { "mcp__" + server + "__" + name }
    }

    func tools() async throws -> [Tool] { [] }
}

enum WireError: Error {
    case transport(Error)
}

final class GeminiStub: @unchecked Sendable {
    struct UploadRecord: Sendable {
        var name: String
        var mimeType: String
        var baseURL: String
        var apiKey: String
    }

    struct DeleteRecord: Sendable {
        var names: [String]
        var baseURL: String
        var apiKey: String
    }

    struct State: Sendable {
        var attempts = 0
        var uploads: [UploadRecord] = []
        var deletions: [DeleteRecord] = []
        var suspendOnAttempt: Int? = nil
        var nextFileIndex = 0
    }

    static let shared = GeminiStub()
    let state = Mutex(State())

    func reset() {
        state.withLock { $0 = State() }
    }

    var attempts: Int { state.withLock { $0.attempts } }
    var uploads: [UploadRecord] { state.withLock { $0.uploads } }
    var deletions: [DeleteRecord] { state.withLock { $0.deletions } }
    var suspendOnAttempt: Int? {
        get { state.withLock { $0.suspendOnAttempt } }
        set { state.withLock { $0.suspendOnAttempt = newValue } }
    }
}

func withTimeout<T: Sendable>(_ seconds: Double = 2, _ operation: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { Optional(await operation()) }
        group.addTask {
            try? await Task.sleep(for: .seconds(seconds))
            return nil
        }
        guard let first = await group.next() else {
            group.cancelAll()
            return nil
        }
        group.cancelAll()
        return first
    }
}
'''

    swift += "enum GeminiFiles {\n"
    swift += r'''
    struct APIRootComponents: Sendable, Hashable {
        var origin: String
        var pathPrefix: String
        var apiVersion: String
    }
'''
    swift += extract("gemini_files")
    swift += r'''
    static func uploadVideo(
        at fileURL: URL,
        mimeType: String,
        displayName: String,
        baseURL: String,
        apiKey: String,
        compat: WireCompat
    ) async throws -> GeminiUploadedFile {
        let stub = GeminiStub.shared
        let shouldSuspend = stub.state.withLock { state -> Bool in
            state.attempts += 1
            if state.suspendOnAttempt == state.attempts {
                state.suspendOnAttempt = nil
                return true
            }
            return false
        }
        if shouldSuspend {
            try await Task.sleep(for: .seconds(60))
        }
        let index = stub.state.withLock { state -> Int in
            state.nextFileIndex += 1
            state.uploads.append(GeminiStub.UploadRecord(
                name: displayName,
                mimeType: mimeType,
                baseURL: baseURL,
                apiKey: apiKey
            ))
            return state.nextFileIndex
        }
        return GeminiUploadedFile(
            name: "files/video-\(index)",
            uri: "https://generativelanguage.googleapis.com/v1beta/files/video-\(index)",
            mimeType: mimeType,
            state: "ACTIVE"
        )
    }

    static func deleteFiles(_ files: [GeminiUploadedFile], baseURL: String, apiKey: String, compat: WireCompat) {
        GeminiStub.shared.state.withLock { state in
            state.deletions.append(GeminiStub.DeleteRecord(
                names: files.map(\.name),
                baseURL: baseURL,
                apiKey: apiKey
            ))
        }
    }
}
'''

    swift += extract("models")
    swift += extract("shared")

    swift += r'''
@MainActor
class PiRPCSession {
    struct Config {
        let displayName: String
        let approveValue: String
        let approveAlwaysValue: String
        let confirmYesLabel: () -> String
        let confirmNoLabel: () -> String
        let missingSessionError: () -> String
        let startFailureError: (String) -> String
        let busyTurnError: () -> String
        let extensionErrorFallback: () -> String
        let notificationFallback: () -> String
        let exitedError: (Int32, String) -> String
    }

    let config: Config
    var onEvent: ((ProviderEvent) -> Void)?
    let configuration: SessionConfiguration
    var process: (any RPCChannel)?
    var readTask: Task<Void, Never>?
    var sessionID: String?
    var started = false
    var stopped = false
    var runtimeMode: RuntimeMode
    var interactionMode: InteractionMode
    var model: String?
    var effort: String?
    var turnActive = false
    var preparationID: UUID?
    var interruptRequested = false
    let launchID: String
    var stream: StreamedTextTracker
    var contextWindow: Int?
    var gateURL: URL?
    var editSnapshots = EditSnapshots()
    var turnError: String?
    var lastReplyText = ""
    var toolNames: [String: String] = [:]
    var toolInputs: [String: JSONValue] = [:]
    var pendingApprovals: [String: ApprovalRequest] = [:]
    var pendingQuestions: [String: String] = [:]
    var sessionGrants: Set<String> = []
    var hiddenCalls: Set<String> = []
    var turnCounter = 0
    var pendingResponses = PendingReplies()
    var requestCounter = 0
    var requests: [JSONValue] = []
    var requestResponder: ((JSONValue) -> JSONValue)? = nil

    init(config: Config, configuration: SessionConfiguration) {
        self.config = config
        let launchID = String(UUID().uuidString.prefix(8))
        self.launchID = launchID
        self.stream = StreamedTextTracker(
            messageID: { "\(launchID)-m-\($0)" },
            thinkingID: { "\(launchID)-t-\($0)" }
        )
        self.configuration = configuration
        self.runtimeMode = configuration.runtimeMode
        self.interactionMode = configuration.interactionMode
        self.model = configuration.model
        self.effort = configuration.effort
        self.sessionID = configuration.resumeID.flatMap { $0.isEmpty ? nil : $0 }
    }
'''
    swift += extract("pi_session_runtime")
    swift += r'''
    @concurrent
    private static func encodePrompt(_ prompt: JSONValue) async -> Data {
        prompt.data() + Data([0x0A])
    }

    func request(_ fields: [String: JSONValue], timeout: Duration = .seconds(30)) async -> JSONValue {
        let recorded = JSONValue.object(fields)
        requests.append(recorded)
        if let responder = requestResponder { return responder(recorded) }
        return ["success": true, "data": .object(["model": .object(["contextWindow": .int(128_000)])])]
    }

    func nextRequestID() -> String {
        requestCounter += 1
        return "tivano-\(requestCounter)"
    }

    func sendUIResponse(_ id: String, value: String) {
        process?.send(["type": .string("extension_ui_response"), "id": .string(id), "value": .string(value)], completion: nil)
    }

    func clearRequests() {}
    func removeLaunchFiles() {}
    func validateStart() throws {}
    func validateResumeID() throws {}
    func extraGateFields(finalReport: Bool) -> [String: JSONValue] { [:] }
    func validateBeforeBusyCheck(_ input: TurnInput) throws {}
    func validateModesForTurn(_ input: TurnInput) throws {}
    func prepareTurn(_ input: TurnInput, preparation: UUID, process: any RPCChannel) async throws -> Bool { true }
    func completeStartup(process: any RPCChannel) async throws {}
    func makePromptFields(for input: TurnInput, turnNumber: Int) -> (fields: [String: JSONValue], promptID: String?) {
        (["type": .string("prompt"), "message": .string(input.text)], nil)
    }
    func willStartTurn(input: TurnInput, promptID: String?) {}
    func didResolveApproval(_ requestID: String, optionID: String) {}
    func handleUnmatchedResponse(id: String, message: JSONValue) {}
    func handleProviderEvent(type: String, message: JSONValue) {}
    func reportUpdateUsage(message: JSONValue, event: JSONValue) {}
    func didFinishAssistantMessage(_ message: JSONValue) {}
    func describeTool(name: String, args: JSONValue) -> ToolCall { ToolCall(kind: .other, title: name, detail: nil) }
    func isDeclinedToolOutput(_ output: String) -> Bool { false }
    func formatToolOutput(_ output: String, isError: Bool) -> String { output }
    func editDiff(name: String, args: JSONValue, details: JSONValue, id: String, isError: Bool) -> [FileEdit]? { nil }
    func willFinishTurn() {}
    func willReportTurnError(_ error: String) {}
    func didCancelRequest(_ target: String) {}
    func handleCustomNotification(_ params: JSONValue) -> Bool { false }
    func handleStatus(key: String, text: String?) {}
    func handleSelect(id: String, params: JSONValue) {}
}

@MainActor
class PiSession: PiRPCSession {
    static let fixtureConfig = Config(
        displayName: "Pi",
        approveValue: "Allow",
        approveAlwaysValue: "Allow for session",
        confirmYesLabel: { "Yes" },
        confirmNoLabel: { "No" },
        missingSessionError: { "Pi no longer has this conversation; starting a new one." },
        startFailureError: { "Pi could not start: \($0)" },
        busyTurnError: { "Pi is still on the last turn." },
        extensionErrorFallback: { "Pi reported an extension error." },
        notificationFallback: { "Pi sent a notification." },
        exitedError: { status, suffix in "Pi exited with status \(status)\(suffix)" }
    )

    init(configuration: SessionConfiguration) {
        super.init(config: Self.fixtureConfig, configuration: configuration)
    }

    override init(config: Config, configuration: SessionConfiguration) {
        super.init(config: config, configuration: configuration)
    }
'''
    swift += extract("pi_session")
    swift += r'''
}

@MainActor
final class TivanoCodeSession: PiSession {
    static let tivanoCodeConfig = Config(
        displayName: "Tivano Code",
        approveValue: "Allow",
        approveAlwaysValue: "Allow for session",
        confirmYesLabel: { "Yes" },
        confirmNoLabel: { "No" },
        missingSessionError: { "Tivano Code no longer has this conversation; starting a new one." },
        startFailureError: { "Tivano Code could not start: \($0)" },
        busyTurnError: { "Tivano Code is still on the last turn." },
        extensionErrorFallback: { "Tivano Code reported an extension error." },
        notificationFallback: { "Tivano Code sent a notification." },
        exitedError: { status, suffix in "Tivano Code exited with status \(status)\(suffix)" }
    )

    nonisolated static let sessionIDPrefix = "pi-"
    static var requestSequence = 0

    let runtimeSessionID: String
    let resumedSessionID: String?
    var activeModel: (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef)? = nil
    var activeAPIKey = ""
    var mcpCalls: [String: Task<Void, Never>] = [:]
    var hiddenToolCalls: [String: String] = [:]
    var turnVideos: [GeminiUploadedFile] = []
    var removeVideos: (() -> Void)? = nil
    var videoUpload: Task<[GeminiUploadedFile], Error>? = nil
    var usesGeminiAPI = false
'''
    swift += extract("tivano_code_session")
    swift += r'''
    private func handleMCPCall(_ message: JSONValue) {}
}
'''

    swift += extract("channel")

    swift += r'''
@MainActor
final class EventLog {
    enum SequenceEvent: Equatable, Sendable {
        case usageLimit
        case turnCompleted(TurnStatus)
    }

    var completed: [(status: TurnStatus, error: String?)] = []
    var notices: [Notice] = []
    var usage: [ContextUsage] = []
    var usageLimits: [Date?] = []
    var sequence: [SequenceEvent] = []
    var contextUsageCleared = 0
    var toolsStarted: [String] = []
    var toolsUpdated: [String] = []
    var todos: [[TodoStep]] = []
    var questions: [QuestionRequest] = []
    var resolved: [String] = []
    var turnStartedIDs: [String?] = []

    func receive(_ event: ProviderEvent) {
        switch event {
        case .turnStarted(let providerTurnID):
            turnStartedIDs.append(providerTurnID)
        case .turnCompleted(let status, let error):
            completed.append((status: status, error: error))
            sequence.append(.turnCompleted(status))
        case .notice(let notice):
            notices.append(notice)
        case .usage(let usage):
            self.usage.append(usage)
        case .usageLimit(let resetsAt):
            usageLimits.append(resetsAt)
            sequence.append(.usageLimit)
        case .contextUsageCleared:
            contextUsageCleared += 1
        case .toolStarted(let id, _):
            toolsStarted.append(id)
        case .toolUpdated(let id, _):
            toolsUpdated.append(id)
        case .todos(let steps):
            todos.append(steps)
        case .question(let request):
            questions.append(request)
        case .requestResolved(let id):
            resolved.append(id)
        default:
            break
        }
    }

    func reset() {
        completed.removeAll()
        notices.removeAll()
        usage.removeAll()
        usageLimits.removeAll()
        sequence.removeAll()
        contextUsageCleared = 0
        toolsStarted.removeAll()
        toolsUpdated.removeAll()
        todos.removeAll()
        questions.removeAll()
        resolved.removeAll()
    }
}

@main
struct Checks {
    static func makeEndpoint(
        id: String = "ep",
        wireProtocol: WireProtocol = .openAIChat,
        baseURL: String = "https://api.example.com/v1",
        presetKind: BuiltInPresetKind? = nil,
        auth: AuthSource = .none,
        models: [ModelSpec] = []
    ) -> BYOKEndpoint {
        BYOKEndpoint(
            id: id,
            name: "Endpoint \(id)",
            presetKind: presetKind,
            baseURL: baseURL,
            wireProtocol: wireProtocol,
            auth: auth,
            models: models
        )
    }

    static func makeSpec(id: String = "model-1", supportsVision: Bool = false) -> ModelSpec {
        ModelSpec(
            id: id,
            name: "Model \(id)",
            contextWindow: 200_000,
            maxOutputTokens: 8_192,
            supportsVision: supportsVision
        )
    }

    static func makeConfig() -> SessionConfiguration {
        var config = SessionConfiguration()
        config.provider = .tivanoCode
        config.workingDirectory = URL(fileURLWithPath: "/work")
        config.runtimeMode = .supervised
        config.interactionMode = .build
        return config
    }

    @MainActor
    static func codemodeRow() throws {
        let session = PiSession(configuration: makeConfig())
        let call = session.describeTool(name: "codemode", args: ["code": .string("const a = 1;\nreturn a;\n")])
        guard call.kind == .other, call.title == "Run script", call.detail == "const a = 1;\nreturn a;" else {
            throw CheckFailure("codemode row was \(call.title) / \(call.detail ?? "nil"): the script must show as written, not as JSON")
        }
        let done = session.formatToolOutput("Script completed\nWall time 0.3 seconds\nOutput:\n\nfound 3", isError: false)
        guard done == "found 3" else { throw CheckFailure("codemode output kept its header: \(done)") }
        let failed = session.formatToolOutput("Script failed\nWall time 12.0 seconds\nOutput:\n\nScript error:\nboom", isError: true)
        guard failed == "Script error:\nboom" else { throw CheckFailure("failed script output was \(failed)") }
        let other = "total 3\nScript completed\nWall time 0.3 seconds\nOutput:\n"
        guard session.formatToolOutput(other, isError: false) == other else { throw CheckFailure("another tool's output was changed") }
    }

    @MainActor
    static func webToolRows() throws {
        let session = PiSession(configuration: makeConfig())
        let fetch = session.describeTool(
            name: "web_fetch",
            args: ["url": .string("https://example.org/docs?a=1")]
        )
        guard fetch.kind == .web, fetch.title == "https://example.org/docs?a=1" else {
            throw CheckFailure("web_fetch row was \(fetch.kind.rawValue) / \(fetch.title); expected .web with the URL title")
        }
        let search = session.describeTool(
            name: "web_search",
            args: ["query": .string("tivano code web search")]
        )
        guard search.kind == .web, search.title == "tivano code web search" else {
            throw CheckFailure("web_search row was \(search.kind.rawValue) / \(search.title); expected .web with the query title")
        }
    }

    @MainActor
    static func editDiffMultiEdit() throws {
        let session = PiSession(configuration: makeConfig())
        let multi: JSONValue = [
            "path": .string("/work/demo.swift"),
            "edits": .array([
                .object(["oldText": .string("let alpha = 1"), "newText": .string("let alpha = 2")]),
                .object(["oldText": .string("let beta = 3"), "newText": .string("let beta = 4")]),
            ]),
        ]
        guard let edits = session.editDiff(name: "edit", args: multi, details: .null, id: "call-1", isError: false),
              edits.count == 1 else {
            throw CheckFailure("Pi 1.10 multi-edit shape did not produce one diff")
        }
        guard edits[0].path == "/work/demo.swift" else {
            throw CheckFailure("multi-edit diff path was \(edits[0].path)")
        }
        guard let diff = edits[0].diff else {
            throw CheckFailure("multi-edit diff was nil")
        }
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for expected in ["-let alpha = 1", "+let alpha = 2", "-let beta = 3", "+let beta = 4"]
        where !lines.contains(expected) {
            throw CheckFailure("multi-edit diff is missing line \(expected): \(diff)")
        }

        let legacy: JSONValue = [
            "path": .string("/work/legacy.swift"),
            "oldText": .string("let legacyOld = 1"),
            "newText": .string("let legacyNew = 2"),
        ]
        guard let legacyEdits = session.editDiff(name: "edit", args: legacy, details: .null, id: "call-2", isError: false),
              legacyEdits.count == 1,
              let legacyDiff = legacyEdits[0].diff else {
            throw CheckFailure("legacy single-edit shape did not produce one diff")
        }
        let legacyLines = legacyDiff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard legacyLines.contains("-let legacyOld = 1"), legacyLines.contains("+let legacyNew = 2") else {
            throw CheckFailure("legacy diff is missing the old/new lines: \(legacyDiff)")
        }
    }

    @MainActor
    static func hashlineEditDiff() throws {
        let session = PiSession(configuration: makeConfig())
        let patch = """
        --- a/demo.swift
        +++ b/demo.swift
        @@ -1,4 +1,5 @@
         let alpha = 1
        -let beta = 2
        +let beta = 3
        +let delta = 4
         let gamma = 3
        """
        let args: JSONValue = [
            "path": .string("/work/demo.swift"),
            "edits": .array([
                .object([
                    "op": .string("replace"),
                    "pos": .string("2#ZP"),
                    "lines": .array([.string("new")]),
                ]),
            ]),
        ]
        let details: JSONValue = [
            "patch": .string(patch),
            "diff": .string("-let beta = 2\n+let beta = 3\n+let delta = 4"),
        ]
        guard let edits = session.editDiff(name: "edit", args: args, details: details, id: "call-hashline", isError: false),
              edits.count == 1 else {
            throw CheckFailure("Hashline edit shape did not produce one diff")
        }
        guard edits[0].path == "/work/demo.swift" else {
            throw CheckFailure("Hashline diff path was \(edits[0].path)")
        }
        guard edits[0].diff == patch else {
            throw CheckFailure("Hashline diff did not carry details.patch: \(edits[0].diff ?? "nil")")
        }
        guard edits[0].additions == 2, edits[0].deletions == 1 else {
            throw CheckFailure("Hashline diff stats were +\(edits[0].additions) -\(edits[0].deletions); expected +2 -1")
        }
        guard session.editDiff(name: "edit", args: args, details: details, id: "call-hashline-error", isError: true) == nil else {
            throw CheckFailure("failed Hashline edit still produced a diff")
        }
    }

    @MainActor
    static func usageOncePerMessage() throws {
        let updates: [JSONValue] = (0..<50).map { n -> JSONValue in
            [
                "type": .string("message_update"),
                "assistantMessageEvent": .object([
                    "type": .string("text_delta"),
                    "delta": .string("chunk-\(n) "),
                ]),
                "usage": .object(["input": .int(100), "output": .int(n)]),
            ]
        }
        let end: JSONValue = [
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "stopReason": .string("stop"),
                "content": .array([.object(["type": .string("text"), "text": .string("final reply")])]),
                "usage": .object(["input": .int(100), "output": .int(50)]),
            ]),
        ]

        let code = TivanoCodeSession(configuration: makeConfig())
        let codeEvents = EventLog()
        code.onEvent = { codeEvents.receive($0) }
        for update in updates { code.handle(update) }
        guard codeEvents.usage.isEmpty else {
            throw CheckFailure("TivanoCodeSession emitted \(codeEvents.usage.count) usage events during message_update; expected 0")
        }
        code.handle(end)
        guard codeEvents.usage.count == 1 else {
            throw CheckFailure("TivanoCodeSession emitted \(codeEvents.usage.count) usage events after message_end; expected 1")
        }
        guard codeEvents.usage[0].usedTokens == 150 else {
            throw CheckFailure("message_end usage was \(codeEvents.usage[0].usedTokens) tokens; expected 150")
        }

        let plain = PiSession(configuration: makeConfig())
        let plainEvents = EventLog()
        plain.onEvent = { plainEvents.receive($0) }
        for update in updates { plain.handle(update) }
        guard plainEvents.usage.count == 50 else {
            throw CheckFailure("plain PiSession emitted \(plainEvents.usage.count) usage events during 50 message_update deltas; expected 50")
        }
        plain.handle(end)
        guard plainEvents.usage.count == 50 else {
            throw CheckFailure("plain PiSession changed usage from 50 to \(plainEvents.usage.count) on message_end; expected 50")
        }
    }

    @MainActor
    static func channelOverflowIsolated() async throws {
        let process = StdioProcess()
        process.errorTail = "runtime stderr tail"
        let closes = CloseCounter()
        let channel = TivanoCodeRuntimeChannel(sessionID: "s1", process: process) { _ in
            closes.count += 1
        }

        process.rejectWrites = true
        let completionLog = BoolLog()
        let payload = Data("{\"type\":\"prompt\"}\n".utf8)
        channel.write(payload, completion: { accepted in completionLog.values.append(accepted) })
        guard completionLog.values == [false] else {
            throw CheckFailure("rejected write completions were \(completionLog.values); expected exactly [false]")
        }
        guard closes.count == 1 else {
            throw CheckFailure("onClose called \(closes.count) times after a rejected write; expected 1")
        }
        guard let finished = await withTimeout(2, {
            for await _ in channel.messages {}
            return true
        }), finished else {
            throw CheckFailure("channel messages stream did not finish after a rejected write")
        }
        guard channel.errorTail.hasPrefix("The agent input queue exceeded 32 MB or the connection closed.") else {
            throw CheckFailure("channel errorTail was \(channel.errorTail)")
        }
        let exitStatus = await withTimeout(2, { await channel.waitForExit() })
        guard let exitStatus, exitStatus == 1 else {
            throw CheckFailure("waitForExit returned \(String(describing: exitStatus)); expected 1")
        }

        channel.write(payload, completion: { _ in })
        channel.terminate()
        guard closes.count == 1 else {
            throw CheckFailure("onClose called \(closes.count) times after a second write and terminate(); expected 1")
        }

        process.rejectWrites = false
        process.written.removeAll()
        let secondCloses = CloseCounter()
        let secondLog = BoolLog()
        let second = TivanoCodeRuntimeChannel(sessionID: "s2", process: process) { _ in
            secondCloses.count += 1
        }
        guard second.isRunning else {
            throw CheckFailure("second channel on the shared process is not running")
        }
        second.write(payload, completion: { accepted in secondLog.values.append(accepted) })
        guard secondLog.values == [true] else {
            throw CheckFailure("second channel write completion was \(secondLog.values); expected [true]")
        }
        guard secondCloses.count == 0, second.isRunning else {
            throw CheckFailure("second channel closed or lost its shared process")
        }
        guard let line = JSONValue.parse(process.written.last ?? Data()),
              line["session"]?.string == "s2" else {
            throw CheckFailure("second channel write did not reach the shared process as session s2")
        }
    }

    @MainActor
    static func modelConfigHeaders() throws {
        let spec = ModelSpec(id: "model-1", name: "Model 1", contextWindow: 200_000, maxOutputTokens: 8_192)
        func makeEndpoint(
            _ wireProtocol: WireProtocol,
            baseURL: String = "https://api.example.com/v1",
            compat: WireCompat = WireCompat()
        ) -> BYOKEndpoint {
            BYOKEndpoint(
                id: "ep",
                name: "Endpoint",
                baseURL: baseURL,
                wireProtocol: wireProtocol,
                auth: .none,
                compat: compat
            )
        }
        func config(_ endpoint: BYOKEndpoint, sessionID: String? = nil) -> JSONValue {
            TivanoCodePiModels.modelConfig(endpoint: endpoint, spec: spec, sessionID: sessionID)
        }

        let omit = config(makeEndpoint(.openAIChat, compat: WireCompat(maxTokensField: .omit)))
        guard omit["omitMaxTokens"]?.bool == true else {
            throw CheckFailure("openAIChat + .omit did not set omitMaxTokens=true")
        }
        let maxTokens = config(makeEndpoint(.openAIChat, compat: WireCompat(maxTokensField: .maxTokens)))
        guard maxTokens["omitMaxTokens"] == nil else {
            throw CheckFailure("openAIChat + .maxTokens must not set omitMaxTokens")
        }
        let responses = config(makeEndpoint(.openAIResponses, compat: WireCompat(maxTokensField: .omit)))
        guard responses["omitMaxTokens"] == nil else {
            throw CheckFailure("openAIResponses + .omit must not set omitMaxTokens")
        }

        let defaultConfig = config(makeEndpoint(.openAIChat))
        guard let defaultAgent = defaultConfig["headers"]?["User-Agent"]?.string, !defaultAgent.isEmpty else {
            throw CheckFailure("default model config is missing a User-Agent header")
        }
        for headerName in ["user-agent", "USER-AGENT", "User-Agent"] {
            let overridden = config(makeEndpoint(
                .openAIChat,
                compat: WireCompat(extraHeaders: [headerName: "custom-agent"])
            ))
            let headers = overridden["headers"]?.object ?? [:]
            let agentKeys = headers.keys.filter { $0.lowercased() == "user-agent" }
            guard agentKeys.count == 1, headers[agentKeys[0]]?.string == "custom-agent" else {
                throw CheckFailure("extraHeaders \(headerName) was overridden or duplicated: \(headers)")
            }
        }

        let opencode = config(
            makeEndpoint(.openAIChat, baseURL: "https://opencode.ai/zen/v1"),
            sessionID: "pi-session-123"
        )
        guard opencode["headers"]?["x-opencode-session"]?.string == "pi-session-123" else {
            throw CheckFailure("opencode.ai base URL is missing x-opencode-session: \(String(describing: opencode["headers"]))")
        }
        let nonOpencode = config(
            makeEndpoint(.openAIChat, baseURL: "https://api.example.com/v1"),
            sessionID: "pi-session-123"
        )
        guard nonOpencode["headers"]?["x-opencode-session"] == nil else {
            throw CheckFailure("non-opencode base URL unexpectedly has x-opencode-session")
        }

        let anthropic = config(makeEndpoint(.anthropicMessages, baseURL: "https://api.anthropic.com/v1/messages"))
        guard anthropic["baseUrl"]?.string == "https://api.anthropic.com" else {
            throw CheckFailure("anthropic sdkBaseURL was \(anthropic["baseUrl"]?.string ?? "nil"); expected the root URL")
        }
        let anthropicSlash = config(makeEndpoint(.anthropicMessages, baseURL: "https://api.anthropic.com/v1/messages/"))
        guard anthropicSlash["baseUrl"]?.string == "https://api.anthropic.com" else {
            throw CheckFailure("anthropic sdkBaseURL with trailing slash was \(anthropicSlash["baseUrl"]?.string ?? "nil")")
        }
    }

    @MainActor
    static func friendlyErrors() throws {
        let endpoint = makeEndpoint()
        let spec = makeSpec()
        let session = TivanoCodeSession(configuration: makeConfig())
        session.activeModel = (endpoint: endpoint, spec: spec, ref: BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
        let log = EventLog()
        session.onEvent = { log.receive($0) }

        let raw = #"429: {"error":{"message":"Too many requests"}}"#
        let expected = BYOKCatalog.friendlyError(endpoint: endpoint, runtimeError: raw)
        let fallback = AppText.localized("Tivano Code reported an error.")
        guard expected.contains(raw) else { throw CheckFailure("stub friendlyError lost the raw text") }

        func beginTurn() {
            session.turnActive = true
            session.turnError = nil
            session.interruptRequested = false
        }

        // message_end with stopReason error reaches the friendly error through didFinishAssistantMessage.
        beginTurn()
        session.handle([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "stopReason": .string("error"),
                "errorMessage": .string(raw),
                "content": .array([.object(["type": .string("text"), "text": .string("partial")])]),
            ]),
        ])
        session.handleProviderEvent(type: "agent_end", message: .object([:]))
        guard let messageEnd = log.completed.last, messageEnd.status == .failed, messageEnd.error == expected else {
            throw CheckFailure("message_end 429 reached \(String(describing: log.completed.last)); expected failed with \(expected)")
        }

        beginTurn()
        session.handle([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "stopReason": .string("error"),
                "content": .array([.object(["type": .string("text"), "text": .string("partial")])]),
            ]),
        ])
        session.handleProviderEvent(type: "agent_end", message: .object([:]))
        guard let missingMessage = log.completed.last, missingMessage.status == .failed, missingMessage.error == fallback else {
            throw CheckFailure("message_end without errorMessage reached \(String(describing: log.completed.last)); expected \(fallback)")
        }

        // auto_retry_start shows the friendly error in its notice, and the localized fallback when absent.
        session.handleProviderEvent(type: "auto_retry_start", message: ["errorMessage": .string(raw)])
        guard let retryNotice = log.notices.last, retryNotice.level == .warning, retryNotice.message == expected else {
            throw CheckFailure("auto_retry_start posted \(String(describing: log.notices.last)); expected warning \(expected)")
        }
        let errorKeyRaw = #"503: {"error":{"message":"overloaded"}}"#
        session.handleProviderEvent(type: "auto_retry_start", message: ["error": .string(errorKeyRaw)])
        let errorKeyExpected = BYOKCatalog.friendlyError(endpoint: endpoint, runtimeError: errorKeyRaw)
        guard let errorKeyNotice = log.notices.last, errorKeyNotice.message == errorKeyExpected else {
            throw CheckFailure("auto_retry_start error key posted \(String(describing: log.notices.last)); expected \(errorKeyExpected)")
        }
        session.handleProviderEvent(type: "auto_retry_start", message: ["attempt": .int(2)])
        let retrying = AppText.localized("Tivano Code is retrying.")
        guard let bareNotice = log.notices.last, bareNotice.message == retrying else {
            throw CheckFailure("auto_retry_start without error text posted \(String(describing: log.notices.last)); expected \(retrying)")
        }

        // auto_retry_end failure fails the turn with the friendly finalError; success leaves the turn open.
        beginTurn()
        session.handleProviderEvent(type: "auto_retry_end", message: [
            "success": .bool(false),
            "finalError": .string(raw),
        ])
        guard let retryEnd = log.completed.last, retryEnd.status == .failed, retryEnd.error == expected else {
            throw CheckFailure("auto_retry_end reached \(String(describing: log.completed.last)); expected \(expected)")
        }
        beginTurn()
        session.handleProviderEvent(type: "auto_retry_end", message: ["success": .bool(false)])
        guard let retryEndMissing = log.completed.last, retryEndMissing.status == .failed, retryEndMissing.error == fallback else {
            throw CheckFailure("auto_retry_end without finalError reached \(String(describing: log.completed.last)); expected \(fallback)")
        }
        beginTurn()
        let completedBeforeSuccess = log.completed.count
        session.handleProviderEvent(type: "auto_retry_end", message: ["success": .bool(true)])
        guard log.completed.count == completedBeforeSuccess else {
            throw CheckFailure("auto_retry_end success must not finish the turn")
        }
        session.turnActive = false

        // An unmatched failed prompt response carries the same friendly error into the failed turn.
        beginTurn()
        session.handle([
            "type": .string("response"),
            "id": .string("unmatched-1"),
            "command": .string("prompt"),
            "success": .bool(false),
            "error": .string(raw),
        ])
        guard let unmatched = log.completed.last, unmatched.status == .failed, unmatched.error == expected else {
            throw CheckFailure("failed prompt response reached \(String(describing: log.completed.last)); expected \(expected)")
        }
        beginTurn()
        session.handle([
            "type": .string("response"),
            "id": .string("unmatched-2"),
            "command": .string("prompt"),
            "success": .bool(false),
        ])
        guard let unmatchedMissing = log.completed.last, unmatchedMissing.status == .failed, unmatchedMissing.error == fallback else {
            throw CheckFailure("failed prompt response without error reached \(String(describing: log.completed.last)); expected \(fallback)")
        }
    }

    @MainActor
    static func legacySessionID() async throws {
        let endpoint = makeEndpoint()
        let spec = makeSpec()
        var config = makeConfig()
        config.resumeID = "legacy-session-id"
        config.transcript = [
            TranscriptMessage(role: .user, text: "earlier question"),
            TranscriptMessage(role: .assistant, text: "earlier answer"),
        ]
        let fresh = TivanoCodeSession(configuration: config)
        guard fresh.resumedSessionID == nil,
              fresh.runtimeSessionID.hasPrefix("pi-"),
              fresh.runtimeSessionID != "legacy-session-id",
              fresh.sessionID == fresh.runtimeSessionID else {
            throw CheckFailure("legacy resumeID did not start a new pi- session: \(fresh.runtimeSessionID)")
        }
        fresh.activeModel = (endpoint: endpoint, spec: spec, ref: BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
        fresh.activeAPIKey = ""
        try await fresh.completeStartup(process: FixtureChannel())
        guard let open = fresh.requests.first(where: { $0["type"]?.string == "open_session" }) else {
            throw CheckFailure("completeStartup did not send open_session")
        }
        let freshFile = TivanoCodeSession.sessionFile(for: fresh.runtimeSessionID).path
        guard freshFile.hasSuffix("\(fresh.runtimeSessionID).jsonl"),
              open["sessionFile"]?.string == freshFile else {
            throw CheckFailure("open_session sessionFile was \(open["sessionFile"]?.string ?? "nil"); expected \(freshFile)")
        }
        guard let seeds = open["seedMessages"]?.array,
              seeds.count == 2,
              seeds[0]["role"]?.string == "user",
              seeds[0]["text"]?.string == "earlier question",
              seeds[1]["role"]?.string == "assistant",
              seeds[1]["text"]?.string == "earlier answer" else {
            throw CheckFailure("legacy session seedMessages did not equal configuration.transcript: \(String(describing: open["seedMessages"]))")
        }

        let resumeID = "pi-12345678-aaaa-bbbb-cccc-1234567890ab"
        var resumedConfig = makeConfig()
        resumedConfig.resumeID = resumeID
        resumedConfig.transcript = [TranscriptMessage(role: .user, text: "ignored seed")]
        let resumed = TivanoCodeSession(configuration: resumedConfig)
        guard resumed.resumedSessionID == resumeID, resumed.runtimeSessionID == resumeID else {
            throw CheckFailure("pi- resumeID did not resume its own session: \(resumed.runtimeSessionID)")
        }
        resumed.activeModel = (endpoint: endpoint, spec: spec, ref: BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
        resumed.activeAPIKey = ""
        try await resumed.completeStartup(process: FixtureChannel())
        guard let resumedOpen = resumed.requests.first(where: { $0["type"]?.string == "open_session" }) else {
            throw CheckFailure("resumed completeStartup did not send open_session")
        }
        let resumedFile = TivanoCodeSession.sessionFile(for: resumeID).path
        guard resumedOpen["sessionFile"]?.string == resumedFile else {
            throw CheckFailure("resumed sessionFile was \(resumedOpen["sessionFile"]?.string ?? "nil"); expected \(resumedFile)")
        }
        guard let resumedSeeds = resumedOpen["seedMessages"]?.array, resumedSeeds.isEmpty else {
            throw CheckFailure("pi- resume sent seedMessages: \(String(describing: resumedOpen["seedMessages"]))")
        }
    }

    @MainActor
    static func deleteSessionFiles() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tivano-session-delete-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let piSessions = root.appendingPathComponent("pi-sessions", isDirectory: true)
        let legacy = root.appendingPathComponent("sessions", isDirectory: true)
        try fm.createDirectory(at: piSessions, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        _ = setenv("TIVANO_CHECK_STORAGE_ROOT", root.path, 1)

        let threadA = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let threadB = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let ownedSession = "pi-\(UUID().uuidString.lowercased())"
        let otherSession = "pi-\(UUID().uuidString.lowercased())"
        let legacySessionID = "legacy-session-id"

        func write(_ url: URL) throws {
            try Data("{}".utf8).write(to: url)
        }

        let removedPi = piSessions.appendingPathComponent("\(ownedSession).jsonl")
        let keptOtherPi = piSessions.appendingPathComponent("\(otherSession).jsonl")
        let keptNonPi = piSessions.appendingPathComponent("\(legacySessionID).jsonl")
        let removedLegacySession = legacy.appendingPathComponent("\(legacySessionID).jsonl")
        let removedLegacyPiSession = legacy.appendingPathComponent("\(ownedSession).jsonl")
        let removedThread = legacy.appendingPathComponent("\(threadA.uuidString.lowercased()).jsonl")
        let removedThreadDash = legacy.appendingPathComponent("\(threadA.uuidString.lowercased())-part2.jsonl")
        let removedThreadUnderscore = legacy.appendingPathComponent("\(threadA.uuidString.lowercased())_part3.jsonl")
        let keptB = legacy.appendingPathComponent("\(threadB.uuidString.lowercased()).jsonl")
        let keptBDash = legacy.appendingPathComponent("\(threadB.uuidString.lowercased())-part2.jsonl")
        let keptUnrelated = legacy.appendingPathComponent("unrelated.jsonl")
        let keptNonJSONL = legacy.appendingPathComponent("\(threadA.uuidString.lowercased()).json")

        let removed = [removedPi, removedLegacySession, removedLegacyPiSession, removedThread, removedThreadDash, removedThreadUnderscore]
        let kept = [keptOtherPi, keptNonPi, keptB, keptBDash, keptUnrelated, keptNonJSONL]
        for url in removed + kept { try write(url) }

        TivanoCodeSession.deleteSessionFiles(threadIDs: [threadA], sessionIDs: [ownedSession, legacySessionID])
        for url in removed where fm.fileExists(atPath: url.path) {
            throw CheckFailure("deleteSessionFiles kept \(url.lastPathComponent)")
        }
        for url in kept where !fm.fileExists(atPath: url.path) {
            throw CheckFailure("deleteSessionFiles removed \(url.lastPathComponent)")
        }
    }

    @MainActor
    static func videoTurn() async throws {
        let spec = makeSpec(id: "gemini-2.5-pro", supportsVision: true)
        let endpoint = makeEndpoint(
            id: "gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            presetKind: .gemini,
            auth: .none,
            models: [spec]
        )
        var config = makeConfig()
        config.byokEndpoints = [endpoint]
        config.model = nil

        let session = TivanoCodeSession(configuration: config)
        let channel = FixtureChannel()
        session.started = true
        session.process = channel
        GeminiStub.shared.reset()

        let video = Attachment(name: "clip.mp4", path: "/tmp/clip.mp4", mimeType: "video/mp4")
        try await session.send(TurnInput(text: "watch", videos: [video]))

        guard let gateIndex = session.requests.firstIndex(where: { $0["type"]?.string == "set_gate" }),
              let modelIndex = session.requests.firstIndex(where: { $0["type"]?.string == "set_model" }),
              modelIndex > gateIndex else {
            throw CheckFailure("video turn did not send set_gate then set_model: \(session.requests)")
        }
        let geminiModel = session.requests[modelIndex]
        guard geminiModel["model"]?["api"]?.string == "google-generative-ai" else {
            throw CheckFailure("video turn set_model api was \(geminiModel["model"]?["api"]?.string ?? "nil"); expected google-generative-ai")
        }
        guard channel.written.count == 1, let prompt = channel.written.first else {
            throw CheckFailure("video turn wrote \(channel.written.count) channel messages; expected one prompt")
        }
        guard prompt["type"]?.string == "prompt",
              let videos = prompt["videos"]?.array, videos.count == 1,
              videos[0]["mimeType"]?.string == "video/mp4",
              videos[0]["fileUri"]?.string == "https://generativelanguage.googleapis.com/v1beta/files/video-1" else {
            throw CheckFailure("video prompt was \(prompt)")
        }
        guard GeminiStub.shared.uploads.count == 1,
              GeminiStub.shared.uploads[0].name == "clip.mp4",
              GeminiStub.shared.uploads[0].mimeType == "video/mp4" else {
            throw CheckFailure("first video upload recorded \(GeminiStub.shared.uploads)")
        }
        guard GeminiStub.shared.deletions.isEmpty else {
            throw CheckFailure("video files were deleted before the turn ended")
        }
        session.finishTurn()
        guard GeminiStub.shared.deletions.count == 1,
              GeminiStub.shared.deletions[0].names == ["files/video-1"] else {
            throw CheckFailure("turn end deletions were \(GeminiStub.shared.deletions)")
        }

        // A second video turn uploads again and refers to the new file.
        let secondVideo = Attachment(name: "second.mp4", path: "/tmp/second.mp4", mimeType: "video/mp4")
        try await session.send(TurnInput(text: "again", videos: [secondVideo]))
        guard GeminiStub.shared.uploads.count == 2,
              GeminiStub.shared.uploads[1].name == "second.mp4" else {
            throw CheckFailure("second video turn uploads were \(GeminiStub.shared.uploads)")
        }
        guard channel.written.count == 2, let secondPrompt = channel.written.last,
              let secondVideos = secondPrompt["videos"]?.array, secondVideos.count == 1,
              secondVideos[0]["fileUri"]?.string == "https://generativelanguage.googleapis.com/v1beta/files/video-2" else {
            throw CheckFailure("second video prompt was \(String(describing: channel.written.last))")
        }
        let secondModel = session.requests.last(where: { $0["type"]?.string == "set_model" })
        guard secondModel?["model"]?["api"]?.string == "google-generative-ai" else {
            throw CheckFailure("second video turn did not keep google-generative-ai")
        }
        session.finishTurn()
        guard GeminiStub.shared.deletions.count == 2,
              GeminiStub.shared.deletions[1].names == ["files/video-2"] else {
            throw CheckFailure("second turn end deletions were \(GeminiStub.shared.deletions)")
        }

        // A plain turn switches the model back to the endpoint's protocol and sends no videos.
        let modelsBeforePlain = session.requests.filter { $0["type"]?.string == "set_model" }.count
        try await session.send(TurnInput(text: "plain"))
        let modelsAfterPlain = session.requests.filter { $0["type"]?.string == "set_model" }
        guard modelsAfterPlain.count == modelsBeforePlain + 1,
              let plainModel = modelsAfterPlain.last else {
            throw CheckFailure("plain turn after video did not send set_model")
        }
        guard plainModel["model"]?["api"]?.string == "openai-completions",
              plainModel["model"]?["provider"]?.string == "tivano-gemini" else {
            throw CheckFailure("plain turn set_model was \(String(describing: plainModel["model"]))")
        }
        guard channel.written.count == 3, let plainPrompt = channel.written.last else {
            throw CheckFailure("plain turn wrote \(channel.written.count) channel messages; expected three")
        }
        guard plainPrompt["type"]?.string == "prompt", plainPrompt["videos"] == nil else {
            throw CheckFailure("plain turn prompt kept videos: \(plainPrompt)")
        }
        guard GeminiStub.shared.uploads.count == 2 else {
            throw CheckFailure("plain turn uploaded a video: \(GeminiStub.shared.uploads)")
        }
        session.finishTurn()
        guard GeminiStub.shared.deletions.count == 2 else {
            throw CheckFailure("plain turn deleted videos: \(GeminiStub.shared.deletions)")
        }

        // Stopping during an upload deletes what was uploaded and starts no prompt.
        let stopSession = TivanoCodeSession(configuration: config)
        let stopChannel = FixtureChannel()
        stopSession.started = true
        stopSession.process = stopChannel
        let uploadsBeforeStop = GeminiStub.shared.uploads.count
        let deletionsBeforeStop = GeminiStub.shared.deletions.count
        let suspendTarget = GeminiStub.shared.attempts + 2
        GeminiStub.shared.suspendOnAttempt = suspendTarget
        let first = Attachment(name: "a.mp4", path: "/tmp/a.mp4", mimeType: "video/mp4")
        let second = Attachment(name: "b.mp4", path: "/tmp/b.mp4", mimeType: "video/mp4")
        let pending = Task { try? await stopSession.send(TurnInput(text: "stopping", videos: [first, second])) }
        var spins = 0
        while GeminiStub.shared.attempts < suspendTarget && spins < 100_000 {
            await Task.yield()
            spins += 1
        }
        guard GeminiStub.shared.attempts == suspendTarget,
              GeminiStub.shared.uploads.count == uploadsBeforeStop + 1 else {
            throw CheckFailure("stop test did not reach the second upload: attempts=\(GeminiStub.shared.attempts) uploads=\(GeminiStub.shared.uploads.count)")
        }
        stopSession.stop()
        await pending.value
        guard stopChannel.written.isEmpty else {
            throw CheckFailure("stopped upload started a prompt: \(stopChannel.written)")
        }
        guard GeminiStub.shared.uploads.count == uploadsBeforeStop + 1 else {
            throw CheckFailure("stopped upload completed the second file: \(GeminiStub.shared.uploads)")
        }
        guard GeminiStub.shared.deletions.count == deletionsBeforeStop + 1,
              GeminiStub.shared.deletions.last?.names == ["files/video-\(uploadsBeforeStop + 1)"] else {
            throw CheckFailure("stop during upload deletions were \(GeminiStub.shared.deletions)")
        }
        guard stopSession.stopped else {
            throw CheckFailure("stop did not mark the session stopped")
        }
    }

    @MainActor
    static func nonVisionImages() async throws {
        let textSpec = makeSpec(id: "text-only", supportsVision: false)
        let visionSpec = makeSpec(id: "vision-1", supportsVision: true)
        let endpoint = makeEndpoint(id: "ep", auth: .none, models: [textSpec, visionSpec])
        var config = makeConfig()
        config.byokEndpoints = [endpoint]
        config.model = "ep/text-only"

        let session = TivanoCodeSession(configuration: config)
        session.activeModel = (endpoint: endpoint, spec: textSpec, ref: BYOKModelRef(endpointID: endpoint.id, modelID: textSpec.id))
        let channel = FixtureChannel()
        session.started = true
        session.process = channel
        ImageEncodeLog.shared.reset()

        let firstImage = Attachment(name: "diagram.png", path: "/tmp/diagram.png", mimeType: "image/png")
        let secondImage = Attachment(name: "chart.jpg", path: "/tmp/chart.jpg", mimeType: "image/jpeg")
        try await session.send(TurnInput(text: "describe", images: [firstImage, secondImage]))

        guard ImageEncodeLog.shared.encodedBatches == [[]] else {
            throw CheckFailure("non-vision model passed images to encoding: \(ImageEncodeLog.shared.encodedBatches)")
        }
        guard channel.written.count == 1, let noVisionPrompt = channel.written.first else {
            throw CheckFailure("non-vision turn wrote \(channel.written.count) messages; expected 1")
        }
        guard noVisionPrompt["images"] == nil else {
            throw CheckFailure("non-vision prompt unexpectedly included images: \(noVisionPrompt)")
        }
        let expectedNote = "describe\n\n[Attached images (model cannot see them): diagram.png, chart.jpg]"
        guard noVisionPrompt["message"]?.string == expectedNote else {
            throw CheckFailure("non-vision prompt message was \(noVisionPrompt["message"]?.string ?? "nil"); expected \(expectedNote)")
        }
        session.finishTurn()

        // Switching to a vision model in prepareTurn sends at most 8 images and no note.
        let tenImages = (1...10).map { index in
            Attachment(name: "img-\(index).png", path: "/tmp/img-\(index).png", mimeType: "image/png")
        }
        try await session.send(TurnInput(text: "look", images: tenImages, model: "ep/vision-1"))

        let expectedNames = (1...8).map { "img-\($0).png" }
        guard ImageEncodeLog.shared.encodedBatches.count == 2,
              ImageEncodeLog.shared.encodedBatches[1] == expectedNames else {
            throw CheckFailure("vision model encoded \(ImageEncodeLog.shared.encodedBatches); expected \(expectedNames)")
        }
        guard channel.written.count == 2, let visionPrompt = channel.written.last else {
            throw CheckFailure("vision turn wrote \(channel.written.count) messages; expected 2")
        }
        guard visionPrompt["message"]?.string == "look" else {
            throw CheckFailure("vision prompt message was \(visionPrompt["message"]?.string ?? "nil"); expected no note")
        }
        guard let encoded = visionPrompt["images"]?.array, encoded.count == 8 else {
            throw CheckFailure("vision prompt carried \(visionPrompt["images"]?.array?.count ?? 0) images; expected 8")
        }
        guard encoded[0]["type"]?.string == "image",
              encoded[0]["mimeType"]?.string == "image/png",
              encoded[0]["data"]?.string == Data("img-1.png".utf8).base64EncodedString(),
              encoded[7]["data"]?.string == Data("img-8.png".utf8).base64EncodedString() else {
            throw CheckFailure("vision prompt encoded unexpected images: \(encoded)")
        }
        session.finishTurn()

        // Plain PiSession keeps the base PiRPCSession hook (every image encoded, no note).
        let pi = PiSession(configuration: makeConfig())
        let piChannel = FixtureChannel()
        pi.started = true
        pi.process = piChannel
        try await pi.send(TurnInput(text: "all", images: tenImages))
        guard ImageEncodeLog.shared.encodedBatches.last?.count == 10,
              let piPrompt = piChannel.written.first,
              piPrompt["images"]?.array?.count == 10,
              piPrompt["message"]?.string == "all" else {
            throw CheckFailure("plain PiSession did not preserve all 10 images: \(String(describing: piChannel.written.first))")
        }
        pi.finishTurn()
    }

    @MainActor
    static func usageLimitEvent() throws {
        let endpoint = makeEndpoint(id: "zai", presetKind: .zai)
        let spec = makeSpec()
        let session = TivanoCodeSession(configuration: makeConfig())
        session.activeModel = (endpoint: endpoint, spec: spec, ref: BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
        let log = EventLog()
        session.onEvent = { log.receive($0) }

        func beginTurn() {
            log.reset()
            session.turnActive = true
            session.turnError = nil
            session.interruptRequested = false
        }

        // A failed turn whose error matches UsageLimitSignal emits .usageLimit before .turnCompleted(.failed).
        let timedLimit = "Your GLM Coding Plan usage limit is reached for this window. Try again in 30m"
        beginTurn()
        session.handle([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "stopReason": .string("error"),
                "errorMessage": .string(timedLimit),
                "content": .array([.object(["type": .string("text"), "text": .string("partial")])]),
            ]),
        ])
        session.handleProviderEvent(type: "agent_end", message: .object([:]))
        guard log.sequence == [.usageLimit, .turnCompleted(.failed)] else {
            throw CheckFailure("usage-limit turn event order was \(log.sequence); expected [.usageLimit, .turnCompleted(.failed)]")
        }
        guard log.usageLimits.count == 1, let resetsAt = log.usageLimits[0] else {
            throw CheckFailure("usage-limit turn did not parse reset time: \(log.usageLimits)")
        }
        let wait = resetsAt.timeIntervalSinceNow
        guard wait > 25 * 60 && wait < 35 * 60 else {
            throw CheckFailure("usage-limit reset wait was \(wait)s; expected ~1800s")
        }

        // A matching usage-limit sentence without a reset time still emits .usageLimit(resetsAt: nil) first.
        let zaiSentence = "Your GLM Coding Plan usage limit is reached for this window. It refreshes on its own; the usage ring shows when. Details at z.ai/manage-apikey/subscription."
        beginTurn()
        session.handleProviderEvent(type: "auto_retry_end", message: [
            "success": .bool(false),
            "finalError": .string(zaiSentence),
        ])
        guard log.sequence == [.usageLimit, .turnCompleted(.failed)] else {
            throw CheckFailure("auto_retry_end usage-limit order was \(log.sequence); expected [.usageLimit, .turnCompleted(.failed)]")
        }
        guard log.usageLimits.count == 1, log.usageLimits[0] == nil else {
            throw CheckFailure("auto_retry_end usage-limit resetsAt was \(log.usageLimits); expected [nil]")
        }

        // A plain 500 error emits no .usageLimit event.
        beginTurn()
        session.handle([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "stopReason": .string("error"),
                "errorMessage": .string("500: Internal server error"),
                "content": .array([.object(["type": .string("text"), "text": .string("partial")])]),
            ]),
        ])
        session.handleProviderEvent(type: "agent_end", message: .object([:]))
        guard log.usageLimits.isEmpty, log.sequence == [.turnCompleted(.failed)] else {
            throw CheckFailure("plain 500 error emitted usageLimit: sequence=\(log.sequence) limits=\(log.usageLimits)")
        }
    }

    @MainActor
    static func rollbackBranch() async throws {
        let promptPrefix = "second prompt goes here and keeps talking beyond forty characters"
        let removed = [promptPrefix + " of the original list", "third prompt"]
        let branchMessages: [JSONValue] = [
            ["entryId": "entry-0", "text": "first prompt"],
            ["entryId": "entry-decoy", "text": .string(promptPrefix + " decoy")],
            ["entryId": "entry-2", "text": .string(promptPrefix + " near expected")],
            ["entryId": "entry-3", "text": "third prompt"],
        ]

        func makeSession(
            messages: [JSONValue],
            branchData: JSONValue,
            turnActive: Bool
        ) -> (TivanoCodeSession, EventLog) {
            let session = TivanoCodeSession(configuration: makeConfig())
            let channel = FixtureChannel()
            session.started = true
            session.process = channel
            session.turnActive = turnActive
            let log = EventLog()
            session.onEvent = { log.receive($0) }
            session.requestResponder = { (request: JSONValue) -> JSONValue in
                switch request["type"]?.string {
                case "get_branch_messages":
                    return ["success": true, "data": ["messages": .array(messages)]]
                case "branch":
                    return ["success": true, "data": branchData]
                default:
                    return ["success": true, "data": ["model": ["contextWindow": 128_000]]]
                }
            }
            return (session, log)
        }

        func expectFailure(
            _ label: String,
            messages: [JSONValue],
            branchData: JSONValue,
            turnActive: Bool
        ) async throws -> TivanoCodeSession {
            let (session, log) = makeSession(messages: messages, branchData: branchData, turnActive: turnActive)
            do {
                _ = try await session.rollback(removing: removed)
                throw CheckFailure("\(label): rollback unexpectedly succeeded")
            } catch let failure as CheckFailure {
                throw failure
            } catch let error as ProviderError {
                guard case .failed = error else {
                    throw CheckFailure("\(label): rollback threw \(error); expected ProviderError.failed")
                }
            } catch let error {
                throw CheckFailure("\(label): rollback threw \(error); expected ProviderError.failed")
            }
            guard log.contextUsageCleared == 0 else {
                throw CheckFailure("\(label): failed rollback emitted \(log.contextUsageCleared) contextUsageCleared events")
            }
            return session
        }

        // Success: matches the first removed prompt by its 40-char prefix nearest `expected`,
        // branches to that entry, returns runtimeSessionID, and emits .contextUsageCleared.
        let (session, log) = makeSession(
            messages: branchMessages,
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        let returned = try await session.rollback(removing: removed)
        guard returned == session.runtimeSessionID else {
            throw CheckFailure("rollback returned \(returned); expected runtimeSessionID \(session.runtimeSessionID)")
        }
        guard log.contextUsageCleared == 1 else {
            throw CheckFailure("rollback emitted \(log.contextUsageCleared) contextUsageCleared events; expected 1")
        }
        let types = session.requests.compactMap { $0["type"]?.string }
        guard let listingIndex = types.firstIndex(of: "get_branch_messages"),
              let branchIndex = types.firstIndex(of: "branch"),
              listingIndex < branchIndex else {
            throw CheckFailure("rollback requests were \(types); expected get_branch_messages then branch")
        }
        let branchEntry = session.requests[branchIndex]["entryId"]?.string
        guard branchEntry == "entry-2" else {
            throw CheckFailure("rollback branched to \(branchEntry ?? "nil"); expected entry-2 near expected")
        }

        // A prompt that matches nothing throws without branching or clearing context usage.
        let mismatch = try await expectFailure(
            "mismatched prompt",
            messages: [
                ["entryId": "entry-0", "text": "first prompt"],
                ["entryId": "entry-1", "text": "second prompt"],
                ["entryId": "entry-2", "text": "third prompt"],
            ],
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        guard !mismatch.requests.contains(where: { $0["type"]?.string == "branch" }) else {
            throw CheckFailure("mismatched prompt still sent branch: \(mismatch.requests)")
        }

        // A matching first prompt whose subsequent removed prompt contradicts the branch fails closed.
        let suffixMismatch = try await expectFailure(
            "mismatched subsequent prompt",
            messages: [
                ["entryId": "entry-0", "text": "first prompt"],
                ["entryId": "entry-1", "text": .string(promptPrefix + " of the original list")],
                ["entryId": "entry-2", "text": "unrelated follow-up"],
            ],
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        guard !suffixMismatch.requests.contains(where: { $0["type"]?.string == "branch" }) else {
            throw CheckFailure("mismatched subsequent prompt still sent branch: \(suffixMismatch.requests)")
        }

        // Fewer branch messages than removed prompts throws before branching.
        let short = try await expectFailure(
            "fewer messages",
            messages: [["entryId": "entry-0", "text": "first prompt"]],
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        guard !short.requests.contains(where: { $0["type"]?.string == "branch" }) else {
            throw CheckFailure("fewer messages still sent branch: \(short.requests)")
        }

        // A runtime that reports cancelled: true fails the rollback despite success: true.
        let cancelled = try await expectFailure(
            "cancelled branch",
            messages: branchMessages,
            branchData: ["cancelled": true, "state": ["messageCount": 4]],
            turnActive: false
        )
        guard cancelled.requests.contains(where: { $0["type"]?.string == "branch" }) else {
            throw CheckFailure("cancelled case never sent branch: \(cancelled.requests)")
        }

        // user_entry emits .turnStarted with the persisted Pi entryId while a turn is active.
        let (entrySession, entryLog) = makeSession(
            messages: branchMessages,
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: true
        )
        entrySession.handleProviderEvent(type: "user_entry", message: ["entryId": .string("entry-42")])
        guard entryLog.turnStartedIDs == ["entry-42"] else {
            throw CheckFailure("user_entry emitted turnStartedIDs \(entryLog.turnStartedIDs); expected [\"entry-42\"]")
        }

        // Direct rollback(to:) branches by persistent entryId without calling get_branch_messages.
        let (directSession, directLog) = makeSession(
            messages: branchMessages,
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        let directReturned = try await directSession.rollback(to: "entry-2")
        guard directReturned == directSession.runtimeSessionID else {
            throw CheckFailure("direct rollback returned \(directReturned); expected \(directSession.runtimeSessionID)")
        }
        guard directLog.contextUsageCleared == 1 else {
            throw CheckFailure("direct rollback emitted \(directLog.contextUsageCleared) contextUsageCleared events; expected 1")
        }
        guard directSession.requests.count == 1,
              directSession.requests[0]["type"]?.string == "branch",
              directSession.requests[0]["entryId"]?.string == "entry-2" else {
            throw CheckFailure("direct rollback requests were \(directSession.requests); expected single branch to entry-2")
        }

        // A failed duplicate turn that never reached the runtime cannot rewind into kept turns.
        let (keptGuardSession, keptGuardLog) = makeSession(
            messages: [["entryId": "entry-0", "text": "first prompt"]],
            branchData: ["cancelled": false, "state": ["messageCount": 0]],
            turnActive: false
        )
        do {
            _ = try await keptGuardSession.rollback(removing: ["first prompt"], keptCount: 1)
            throw CheckFailure("keptCount guard: rollback unexpectedly removed kept turn")
        } catch let failure as CheckFailure {
            throw failure
        } catch is ProviderError {
            // Expected refusal.
        }
        guard keptGuardLog.contextUsageCleared == 0,
              !keptGuardSession.requests.contains(where: { $0["type"]?.string == "branch" }) else {
            throw CheckFailure("keptCount guard still branched or cleared context: \(keptGuardSession.requests)")
        }

        // Mixed legacy + tracked range: beforeEntryID bounds the match strictly before the later tracked turn.
        let (mixedSession, mixedLog) = makeSession(
            messages: [
                ["entryId": "entry-0", "text": "first prompt"],
                ["entryId": "entry-1", "text": "legacy second prompt"],
                ["entryId": "entry-2", "text": "tracked third prompt"],
            ],
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        let mixedReturned = try await mixedSession.rollback(
            removing: ["legacy second prompt", "tracked third prompt"],
            keptCount: 1,
            beforeEntryID: "entry-2"
        )
        guard mixedReturned == mixedSession.runtimeSessionID, mixedLog.contextUsageCleared == 1 else {
            throw CheckFailure("mixed rollback returned \(mixedReturned), cleared=\(mixedLog.contextUsageCleared)")
        }
        guard mixedSession.requests.last?["type"]?.string == "branch",
              mixedSession.requests.last?["entryId"]?.string == "entry-1" else {
            throw CheckFailure("mixed rollback requests were \(mixedSession.requests); expected branch to entry-1")
        }

        // Mixed range fails closed when no entry between keptCount and beforeEntryID matches the first removed prompt.
        let (mixedMissingSession, mixedMissingLog) = makeSession(
            messages: [
                ["entryId": "entry-0", "text": "first prompt"],
                ["entryId": "entry-2", "text": "tracked third prompt"],
            ],
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: false
        )
        do {
            _ = try await mixedMissingSession.rollback(
                removing: ["legacy second prompt", "tracked third prompt"],
                keptCount: 1,
                beforeEntryID: "entry-2"
            )
            throw CheckFailure("mixed missing guard: rollback unexpectedly rewound only to later tracked turn")
        } catch let failure as CheckFailure {
            throw failure
        } catch is ProviderError {
            // Expected refusal.
        }
        guard mixedMissingLog.contextUsageCleared == 0,
              !mixedMissingSession.requests.contains(where: { $0["type"]?.string == "branch" }) else {
            throw CheckFailure("mixed missing guard still branched: \(mixedMissingSession.requests)")
        }

        // An active turn is refused before any request.
        let busy = try await expectFailure(
            "turn active",
            messages: branchMessages,
            branchData: ["cancelled": false, "state": ["messageCount": 1]],
            turnActive: true
        )
        guard busy.requests.isEmpty else {
            throw CheckFailure("turnActive rollback sent requests: \(busy.requests)")
        }
    }

    @MainActor
    static func todoHiddenEmitsTodos() throws {
        let session = TivanoCodeSession(configuration: makeConfig())
        let channel = FixtureChannel()
        session.started = true
        session.process = channel
        let log = EventLog()
        session.onEvent = { log.receive($0) }

        let items: JSONValue = [
            ["text": .string("Plan the change"), "content": .string("Plan the change"), "status": .string("pending")],
            ["text": .string("Edit the files"), "content": .string("Edit the files"), "status": .string("in_progress")],
            ["text": .string("Run the checks"), "content": .string("Run the checks"), "status": .string("done")],
        ]
        session.handle([
            "type": .string("tool_execution_start"),
            "toolCallId": .string("todo-1"),
            "toolName": .string("todo"),
            "args": .object(["items": items]),
        ])
        guard log.toolsStarted.isEmpty else {
            throw CheckFailure("todo started a tool row: \(log.toolsStarted)")
        }
        session.handle([
            "type": .string("tool_execution_end"),
            "toolCallId": .string("todo-1"),
            "toolName": .string("todo"),
            "result": .object([
                "content": .array([.object(["type": .string("text"), "text": .string("Todo list updated")])]),
                "details": .object(["items": items]),
            ]),
            "isError": .bool(false),
        ])
        guard log.toolsUpdated.isEmpty else {
            throw CheckFailure("todo updated a tool row: \(log.toolsUpdated)")
        }
        guard log.todos.count == 1, let steps = log.todos.last else {
            throw CheckFailure("todo emitted \(log.todos.count) todo lists; expected 1")
        }
        guard steps.count == 3,
              steps[0].text == "Plan the change", steps[0].status == .pending,
              steps[1].text == "Edit the files", steps[1].status == .active,
              steps[2].text == "Run the checks", steps[2].status == .done else {
            throw CheckFailure("todo steps were \(steps.map { "\($0.text)=\($0.status.rawValue)" })")
        }

        // A failed todo leaves the list as it was: no .todos and no tool row.
        session.handle([
            "type": .string("tool_execution_start"),
            "toolCallId": .string("todo-2"),
            "toolName": .string("todo"),
            "args": .object(["items": .array([])]),
        ])
        session.handle([
            "type": .string("tool_execution_end"),
            "toolCallId": .string("todo-2"),
            "toolName": .string("todo"),
            "result": .object([
                "content": .array([.object(["type": .string("text"), "text": .string("error")])]),
                "details": .object(["items": items]),
            ]),
            "isError": .bool(true),
        ])
        guard log.todos.count == 1 else {
            throw CheckFailure("failed todo emitted another todo list: \(log.todos.count)")
        }
        guard log.toolsStarted.isEmpty, log.toolsUpdated.isEmpty else {
            throw CheckFailure("failed todo emitted a tool row: started=\(log.toolsStarted) updated=\(log.toolsUpdated)")
        }
    }

    @MainActor
    static func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    @MainActor
    static func askUserStructuredQuestion() async throws {
        let session = TivanoCodeSession(configuration: makeConfig())
        let channel = FixtureChannel()
        session.started = true
        session.process = channel
        let log = EventLog()
        session.onEvent = { log.receive($0) }

        let questions: JSONValue = [
            [
                "id": .string("q1"),
                "header": .string("Frameworks"),
                "prompt": .string("Which frameworks should the plan use?"),
                "choices": [["label": "A", "detail": "Fast"], ["label": "B"]],
                "allowsMultiple": .bool(true),
                "allowsOther": .bool(false),
                "isSecret": .bool(false),
            ],
            [
                "id": .string("q2"),
                "header": .string("Token"),
                "prompt": .string("Paste the token to use"),
                "choices": .array([]),
                "allowsMultiple": .bool(false),
                "allowsOther": .bool(true),
                "isSecret": .bool(true),
            ],
        ]
        session.handle([
            "type": .string("tool_execution_start"),
            "toolCallId": .string("call-ask"),
            "toolName": .string("ask_user"),
            "args": .object(["questions": questions]),
        ])
        guard log.toolsStarted.isEmpty else {
            throw CheckFailure("ask_user started a tool row: \(log.toolsStarted)")
        }
        session.handle([
            "type": .string("extension_ui_request"),
            "id": .string("ask-1"),
            "method": .string("ask_user"),
            "questions": questions,
        ])
        guard log.questions.count == 1, let request = log.questions.last else {
            throw CheckFailure("ask_user emitted \(log.questions.count) questions requests; expected 1")
        }
        guard request.id == "ask-1", request.questions.count == 2 else {
            throw CheckFailure("ask_user request \(request.id) had \(request.questions.count) questions; expected ask-1 with 2")
        }
        let first = request.questions[0]
        guard first.id == "q1",
              first.prompt == "Which frameworks should the plan use?",
              first.choices.map(\.label) == ["A", "B"],
              first.choices.first?.detail == "Fast",
              first.allowsMultiple, !first.allowsOther, !first.isSecret else {
            throw CheckFailure("ask_user first question was \(first)")
        }
        let second = request.questions[1]
        guard second.id == "q2",
              second.prompt == "Paste the token to use",
              second.choices.isEmpty,
              !second.allowsMultiple, second.allowsOther, second.isSecret else {
            throw CheckFailure("ask_user second question was \(second)")
        }

        let deliveredLog = BoolLog()
        session.answerQuestion(
            "ask-1",
            answers: ["q1": ["A", "B"]],
            written: ["q2": "custom-val"],
            delivered: { deliveredLog.values.append($0) }
        )
        guard channel.written.count == 1, let response = channel.written.last else {
            throw CheckFailure("answerQuestion wrote \(channel.written.count) messages; expected 1")
        }
        guard response["type"]?.string == "extension_ui_response",
              response["id"]?.string == "ask-1",
              response["cancelled"]?.bool != true,
              response["answers"]?["q1"]?.array?.compactMap(\.string) == ["A", "B"],
              response["written"]?["q2"]?.string == "custom-val" else {
            throw CheckFailure("answerQuestion wrote \(response); expected answers+written for ask-1")
        }
        await settle { !log.resolved.isEmpty }
        guard log.resolved == ["ask-1"], deliveredLog.values == [true] else {
            throw CheckFailure("answerQuestion resolved \(log.resolved); expected [ask-1]")
        }

        // The tool's own end is hidden too: ask_user has no timeline row.
        session.handle([
            "type": .string("tool_execution_end"),
            "toolCallId": .string("call-ask"),
            "toolName": .string("ask_user"),
            "result": .object([
                "content": .array([.object(["type": .string("text"), "text": .string("Answered")])]),
                "details": .object([
                    "cancelled": .bool(false),
                    "answers": .object(["q1": .array([.string("A"), .string("B")])]),
                    "written": .object(["q2": .string("custom-val")]),
                ]),
            ]),
            "isError": .bool(false),
        ])
        guard log.toolsUpdated.isEmpty else {
            throw CheckFailure("ask_user end updated a tool row: \(log.toolsUpdated)")
        }

        // A confirm guarding one of Pi's own tool calls carries its own yes (what a head under
        // full access answers with); any other confirm, select or input stays a question.
        guard request.approval == nil else { throw CheckFailure("ask_user must not carry an approval") }
        func confirm(_ id: String) -> QuestionRequest? {
            session.handle([
                "type": .string("extension_ui_request"), "id": .string(id), "method": .string("confirm"),
                "title": .string("Destructive command"), "message": .string("rm -rf build"),
            ])
            return log.questions.last { $0.id == id }
        }
        func tool(_ type: String, _ id: String, _ name: String) {
            session.handle(["type": .string(type), "toolCallId": .string(id), "toolName": .string(name), "args": .object([:])])
        }
        log.reset()
        guard let idle = confirm("confirm-idle"), idle.approval == nil else {
            throw CheckFailure("a confirm with no tool call in flight must stay a question")
        }
        tool("tool_execution_start", "custom", "deploy_wizard")
        guard let custom = confirm("confirm-custom"), custom.approval == nil else {
            throw CheckFailure("a confirm from an extension's own tool must stay a question")
        }
        tool("tool_execution_end", "custom", "deploy_wizard")
        tool("tool_execution_start", "shell", "bash")
        guard let guarded = confirm("confirm-1"), let approval = guarded.approval else {
            throw CheckFailure("a confirm guarding a bash call must carry the answer that approves it")
        }
        // A write that fails leaves the request open, so the same answer can go again.
        let failed = BoolLog()
        channel.failSends(true)
        session.answerQuestion("confirm-1", answers: approval, written: [:], delivered: { failed.values.append($0) })
        await settle { !failed.values.isEmpty }
        guard failed.values == [false], log.resolved.isEmpty else {
            throw CheckFailure("an undelivered answer resolved the request: \(log.resolved)")
        }
        channel.failSends(false)
        session.answerQuestion("confirm-1", answers: approval, written: [:], delivered: { _ in })
        await settle { !log.resolved.isEmpty }
        guard channel.written.last?["id"]?.string == "confirm-1",
              channel.written.last?["confirmed"]?.bool == true, log.resolved == ["confirm-1"] else {
            throw CheckFailure("approving a confirm wrote \(String(describing: channel.written.last))")
        }
        tool("tool_execution_end", "shell", "bash")
        guard let after = confirm("confirm-after"), after.approval == nil else {
            throw CheckFailure("a confirm after the call ended must stay a question")
        }
        session.handle([
            "type": .string("extension_ui_request"),
            "id": .string("input-1"),
            "method": .string("input"),
            "title": .string("Branch name"),
        ])
        guard log.questions.last?.id == "input-1", log.questions.last?.approval == nil else {
            throw CheckFailure("an input dialog must stay a question for the user")
        }

        // An empty answer is a dismiss: the response is cancelled and the request is resolved.
        log.reset()
        session.handle([
            "type": .string("extension_ui_request"),
            "id": .string("ask-2"),
            "method": .string("ask_user"),
            "questions": .array([questions[1]!]),
        ])
        guard log.questions.count == 1, log.questions[0].id == "ask-2" else {
            throw CheckFailure("second ask_user request was \(log.questions)")
        }
        let writtenBefore = channel.written.count
        session.answerQuestion("ask-2", answers: [:], written: [:], delivered: { _ in })
        let sent = Array(channel.written.dropFirst(writtenBefore))
        guard sent.count == 1, let cancelled = sent.last else {
            throw CheckFailure("cancelled answerQuestion wrote \(sent.count) messages; expected 1")
        }
        guard cancelled["type"]?.string == "extension_ui_response",
              cancelled["id"]?.string == "ask-2",
              cancelled["cancelled"]?.bool == true else {
            throw CheckFailure("cancelled answerQuestion wrote \(cancelled); expected cancelled ask-2")
        }
        await settle { !log.resolved.isEmpty }
        guard log.resolved == ["ask-2"] else {
            throw CheckFailure("cancelled answerQuestion resolved \(log.resolved); expected [ask-2]")
        }
    }

    @MainActor
    static func reportFailure(_ name: String, _ error: Error) {
        if let failure = error as? CheckFailure {
            print("FAIL \(name): \(failure.reason)")
        } else {
            print("FAIL \(name): \(error)")
        }
    }

    @MainActor
    static func main() async {
        var passed = true

        func run(_ name: String, _ body: @MainActor () throws -> Void) {
            do {
                try body()
                print("PASS \(name)")
            } catch {
                passed = false
                reportFailure(name, error)
            }
        }

        func runAsync(_ name: String, _ body: @MainActor () async throws -> Void) async {
            do {
                try await body()
                print("PASS \(name)")
            } catch {
                passed = false
                reportFailure(name, error)
            }
        }

        run("codemode_row", codemodeRow)
        run("web_tool_rows", webToolRows)
        run("todo_hidden_emits_todos", todoHiddenEmitsTodos)
        await runAsync("ask_user_structured_question", askUserStructuredQuestion)
        run("edit_diff_multi_edit", editDiffMultiEdit)
        run("hashline_edit_diff", hashlineEditDiff)
        run("usage_once_per_message", usageOncePerMessage)
        await runAsync("channel_overflow_isolated", channelOverflowIsolated)
        run("model_config_headers", modelConfigHeaders)
        run("friendly_errors", friendlyErrors)
        await runAsync("legacy_session_id", legacySessionID)
        run("delete_session_files", deleteSessionFiles)
        await runAsync("video_turn", videoTurn)
        await runAsync("non_vision_images", nonVisionImages)
        run("usage_limit_event", usageLimitEvent)
        await runAsync("rollback_branch", rollbackBranch)

        if !passed {
            print("FAIL tivano_code_session_checks: one or more cases failed")
            exit(1)
        }
    }
}
'''
    return swift


def main() -> int:
    try:
        swift = build_source()
    except Exception as error:  # Missing/duplicate extraction markers fail loudly.
        print(f"FAIL extract: {error}")
        return 1

    with tempfile.TemporaryDirectory(prefix="tivano-code-session-") as folder:
        out = Path(folder)
        source, binary = out / "Checks.swift", out / "checks"
        source.write_text(swift)

        compile_result = subprocess.run(
            ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", str(source), "-o", str(binary)],
            cwd=out,
            text=True,
            capture_output=True,
            timeout=180,
        )
        if compile_result.returncode != 0:
            if compile_result.stdout:
                print(compile_result.stdout, end="")
            if compile_result.stderr:
                print(compile_result.stderr, end="", file=sys.stderr)
            print(f"FAIL compile: swiftc exited with status {compile_result.returncode}")
            return 1

        environment = os.environ.copy()
        environment.update(HOME=str(out), TMPDIR=str(out))
        run_result = subprocess.run(
            [str(binary)],
            cwd=out,
            env=environment,
            text=True,
            capture_output=True,
            timeout=90,
        )
        if run_result.stdout:
            print(run_result.stdout, end="")
        if run_result.stderr:
            print(run_result.stderr, end="", file=sys.stderr)
        if run_result.returncode != 0:
            if "FAIL " not in (run_result.stdout or ""):
                print(f"FAIL run: fixture exited with status {run_result.returncode}")
            return run_result.returncode
        return 0


if __name__ == "__main__":
    sys.exit(main())
