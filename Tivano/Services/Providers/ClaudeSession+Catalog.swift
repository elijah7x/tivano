import Foundation

/// Reading Claude Code's model list without starting a chat.
extension ClaudeSession {
    /// The user's own settings are read because they can name another backend, whose models
    /// differ. Hooks are off, and with no `--mcp-config` the strict flag starts no MCP
    /// server, so asking for the list runs nothing of the user's.
    nonisolated static let catalogProbeArguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--setting-sources", "user",
        "--settings", #"{"disableAllHooks":true}"#,
        "--strict-mcp-config", "--no-session-persistence",
    ]

    /// The models the installed CLI offers, from the `initialize` handshake alone: no prompt
    /// is sent, so nothing is spent.
    static func listModels(executable: URL, environment: [String: String], seconds: Int = 20) async throws -> [ModelOption] {
        let process = StdioProcess(
            executable: executable,
            arguments: catalogProbeArguments,
            directory: FileManager.default.temporaryDirectory,
            environment: environment
        )
        try process.start()
        defer { process.terminate() }
        let requestID = "tivano-models"
        process.send([
            "type": "control_request",
            "request_id": .string(requestID),
            "request": ["subtype": "initialize", "hooks": .null],
        ])
        return try await withDeadline(seconds: seconds, provider: "Claude", operation: "initialize") {
            for await message in process.messages {
                guard message["type"]?.string == "control_response",
                      let response = message["response"],
                      response["request_id"]?.string == requestID else { continue }
                guard response["subtype"]?.string != "error", let result = response["response"] else { break }
                return models(in: result)
            }
            return []
        }
    }

    /// Changes when the CLI is updated: a native install points its link at another version,
    /// a package manager rewrites the file in place.
    nonisolated static func binaryIdentity(_ executable: URL) -> String {
        let path = executable.resolvingSymlinksInPath().path
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        return "\(path)|\(modified?.timeIntervalSince1970 ?? 0)"
    }
}
