import Foundation

enum MCPProviderConfig {
    static func claude(_ servers: [MCPResolvedServer]) -> JSONValue {
        var entries: [String: JSONValue] = [:]
        for server in servers {
            if server.isRemote {
                var entry: [String: JSONValue] = [
                    "type": "http",
                    "url": .string(server.url ?? ""),
                ]
                if !server.headers.isEmpty {
                    entry["headers"] = .object(server.headers.mapValues(JSONValue.string))
                }
                entries[server.id] = .object(entry)
            } else {
                var entry: [String: JSONValue] = [
                    "command": .string(server.command ?? ""),
                    "args": .array(server.args.map(JSONValue.string)),
                ]
                if !server.env.isEmpty {
                    entry["env"] = .object(server.env.mapValues(JSONValue.string))
                }
                entries[server.id] = .object(entry)
            }
        }
        return .object(["mcpServers": .object(entries)])
    }

    static func codex(_ servers: [MCPResolvedServer]) -> JSONValue {
        var entries: [String: JSONValue] = [:]
        for server in servers {
            if server.isRemote {
                var entry: [String: JSONValue] = ["url": .string(server.url ?? "")]
                if !server.headers.isEmpty {
                    entry["http_headers"] = .object(server.headers.mapValues(JSONValue.string))
                }
                entries[server.id] = .object(entry)
            } else {
                var entry: [String: JSONValue] = [
                    "command": .string(server.command ?? ""),
                    "args": .array(server.args.map(JSONValue.string)),
                ]
                if !server.env.isEmpty {
                    entry["env"] = .object(server.env.mapValues(JSONValue.string))
                }
                entries[server.id] = .object(entry)
            }
        }
        return .object(["mcp_servers": .object(entries)])
    }

    static func copilot(_ servers: [MCPResolvedServer]) -> JSONValue {
        var entries: [String: JSONValue] = [:]
        for server in servers {
            if server.isRemote {
                entries[server.id] = .object([
                    "type": "http",
                    "url": .string(server.url ?? ""),
                    "headers": .object(server.headers.mapValues(JSONValue.string)),
                    "tools": .array([.string("*")]),
                ])
            } else {
                let entry: [String: JSONValue] = [
                    "type": "local",
                    "command": .string(server.command ?? ""),
                    "args": .array(server.args.map(JSONValue.string)),
                    "env": .object(server.env.mapValues(JSONValue.string)),
                    "tools": .array([.string("*")]),
                ]
                entries[server.id] = .object(entry)
            }
        }
        return .object(["mcpServers": .object(entries)])
    }

    static func acpServers(allowsHTTP: Bool) -> (servers: JSONValue, skipped: [String]) {
        guard let data = try? Data(contentsOf: MCPPaths.claudeConfigURL),
              let parsed = JSONValue.parse(data),
              let object = parsed["mcpServers"]?.object, !object.isEmpty
        else { return (.array([]), []) }
        var servers: [JSONValue] = []
        var skipped: [String] = []
        var resolvedCommands: [String: URL?] = [:]
        func resolveCommand(_ command: String) -> URL? {
            if let cached = resolvedCommands[command] { return cached }
            let resolved: URL?
            if command.isEmpty {
                resolved = nil
            } else if command.contains("/") {
                let path = (command as NSString).expandingTildeInPath
                resolved = FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
            } else {
                resolved = LoginEnvironment.which(command)
            }
            resolvedCommands.updateValue(resolved, forKey: command)
            return resolved
        }
        for id in object.keys.sorted() {
            let entry = object[id] ?? .null
            if entry["type"]?.string == "http" || entry["url"]?.string != nil {
                let url = entry["url"]?.string ?? ""
                let headers = entry["headers"]?.object ?? [:]
                let headerList = headers.keys.sorted().map { key in
                    JSONValue.object(["name": .string(key), "value": .string(headers[key]?.string ?? "")])
                }
                if allowsHTTP {
                    servers.append(.object([
                        "type": .string("http"),
                        "name": .string(id),
                        "url": .string(url),
                        "headers": .array(headerList),
                    ]))
                } else {
                    guard let resolved = resolveCommand("npx") else {
                        skipped.append(id)
                        continue
                    }
                    var args: [JSONValue] = [.string("-y"), .string("mcp-remote"), .string(url)]
                    var envList: [JSONValue] = []
                    // mcp-remote expands ${NAME} in --header values from its own
                    // environment, so secrets ride in env instead of the server's args.
                    for (index, key) in headers.keys.sorted().enumerated() {
                        let name = "MCP_HEADER_\(index)"
                        args += [.string("--header"), .string("\(key): ${\(name)}")]
                        envList.append(.object(["name": .string(name), "value": .string(headers[key]?.string ?? "")]))
                    }
                    servers.append(.object([
                        "name": .string(id),
                        "command": .string(resolved.path),
                        "args": .array(args),
                        "env": .array(envList),
                    ]))
                }
            } else {
                guard let resolved = resolveCommand(entry["command"]?.string ?? "") else {
                    skipped.append(id)
                    continue
                }
                let env = entry["env"]?.object ?? [:]
                let envList = env.keys.sorted().map { key in
                    JSONValue.object(["name": .string(key), "value": .string(env[key]?.string ?? "")])
                }
                servers.append(.object([
                    "name": .string(id),
                    "command": .string(resolved.path),
                    "args": .array(entry["args"]?.array ?? []),
                    "env": .array(envList),
                ]))
            }
        }
        return (.array(servers), skipped)
    }

    static func writeAll(_ servers: [MCPResolvedServer]) {
        try? FileManager.default.removeItem(at: legacyGeminiSettingsURL)
        if servers.isEmpty {
            for url in [MCPPaths.claudeConfigURL, MCPPaths.codexConfigURL, MCPPaths.copilotConfigURL] {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        write(claude(servers), to: MCPPaths.claudeConfigURL)
        write(codex(servers), to: MCPPaths.codexConfigURL)
        write(copilot(servers), to: MCPPaths.copilotConfigURL)
    }

    // An entry here switches that server off for the session by name. Only the server's own name may be used,
    // because a nested table's path (`imap-email.env`) names an entry that exists nowhere in the user's config and makes Codex reject its whole configuration, which fails every turn at once.
    static func codexUserServerNames() -> [String] {
        let url = URL(fileURLWithPath: LoginEnvironment.homeDirectory).appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var names = Set<String>()
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[mcp_servers.") else { continue }
            var rest = String(line.dropFirst("[mcp_servers.".count))
            guard let end = rest.firstIndex(of: "]") else { continue }
            let tail = String(rest[rest.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            guard tail.isEmpty || tail.hasPrefix("#") else { continue }
            rest = String(rest[..<end])
            // A quoted first segment is the name literally, in either TOML quote; an
            // unquoted one is the server's name only up to the first dot, which is what
            // a nested table (`[mcp_servers.imap-email.env]`) splits on.
            let quote: Character? = rest.hasPrefix("'") ? "'" : (rest.hasPrefix("\"") ? "\"" : nil)
            var name: String
            if let quote {
                let remainder = rest.dropFirst()
                guard let close = remainder.firstIndex(of: quote) else { continue }
                name = String(remainder[..<close])
            } else if let dot = rest.firstIndex(of: ".") {
                name = String(rest[..<dot])
            } else {
                name = rest
            }
            name = name.trimmingCharacters(in: .whitespaces)
            // Only a plain server name goes out: the provider applies this object as a
            // config patch, where a dot or a quote is read as a path, which mints the
            // very entry that made it reject its whole configuration.
            guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" || $0 == "'" || $0 == "\"" || $0 == "," || $0 == "." }) else { continue }
            names.insert(name)
        }
        return names.sorted()
    }

    static func codexOverrides() -> JSONValue? {
        guard let data = try? Data(contentsOf: MCPPaths.codexConfigURL),
              let parsed = JSONValue.parse(data),
              var object = parsed["mcp_servers"]?.object, !object.isEmpty
        else { return nil }
        // With servers connected in Settings they are the only ones the session sees, so the user's own Codex servers are switched off for this session by name.
        // (`enabled = false` is a config override, the file itself is never touched.)
        for name in codexUserServerNames() where object[name] == nil {
            object[name] = .object(["enabled": .bool(false)])
        }
        return .object(object)
    }

    static func claudeConfigPath() -> String? {
        guard serversPresent(in: MCPPaths.claudeConfigURL, key: "mcpServers") else { return nil }
        return MCPPaths.claudeConfigURL.path
    }

    static func copilotConfigJSON() -> String? {
        guard let data = try? Data(contentsOf: MCPPaths.copilotConfigURL),
              let parsed = JSONValue.parse(data),
              let object = parsed["mcpServers"]?.object, !object.isEmpty
        else { return nil }
        return parsed.compactString
    }

    static func copilotUserServerNames() -> [String] {
        let url = URL(fileURLWithPath: LoginEnvironment.homeDirectory)
            .appendingPathComponent(".copilot/mcp-config.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any]
        else { return [] }
        return servers.keys.sorted()
    }

    static func copilotArguments() -> [String] {
        guard let json = copilotConfigJSON() else { return [] }
        var ids = Set<String>()
        if let data = json.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = root["mcpServers"] as? [String: Any] {
            ids = Set(servers.keys)
        }
        // The CLI accepts `@<path>` here; the resolved config — secrets included —
        // reaches it through a per-process file instead of argv.
        guard let configURL = sessionConfigFile(json: json) else { return [] }
        var arguments = ["--additional-mcp-config", "@\(configURL.path)"]
        for name in copilotUserServerNames() where !ids.contains(name) {
            arguments += ["--disable-mcp-server", name]
        }
        if ids.contains("github") {
            arguments.append("--disable-builtin-mcps")
        }
        return arguments
    }

    static func copilotProbeArguments() -> [String] {
        var arguments: [String] = []
        for name in copilotUserServerNames() {
            arguments += ["--disable-mcp-server", name]
        }
        arguments.append("--disable-builtin-mcps")
        return arguments
    }

    /// A per-process copy of the resolved Copilot config. Stale session files belong to
    /// dead launches — each edition has a single writer for this directory — and are dropped.
    private static func sessionConfigFile(json: String) -> URL? {
        let directory = MCPPaths.directory
        let url = directory.appendingPathComponent("copilot-session-\(ProcessInfo.processInfo.processIdentifier).json")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix("copilot-session-") && name != url.lastPathComponent {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        guard let data = json.data(using: .utf8), MCPPaths.writePrivate(data, to: url) else { return nil }
        return url
    }

    static func opencodeEnvironment() -> [String: String] {
        guard let data = try? Data(contentsOf: MCPPaths.claudeConfigURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any], !servers.isEmpty
        else { return [:] }
        var mcp: [String: Any] = [:]
        for (id, value) in servers {
            guard let entry = value as? [String: Any] else { continue }
            if (entry["type"] as? String) == "http" {
                var remote: [String: Any] = [
                    "type": "remote",
                    "url": entry["url"] as? String ?? "",
                    "enabled": true,
                ]
                let headers = stringMap(entry["headers"])
                if !headers.isEmpty { remote["headers"] = headers }
                mcp[id] = remote
            } else {
                guard let command = entry["command"] as? String, !command.isEmpty else { continue }
                let args = stringArray(entry["args"])
                var local: [String: Any] = [
                    "type": "local",
                    "command": [command] + args,
                    "enabled": true,
                ]
                let environment = stringMap(entry["env"])
                if !environment.isEmpty { local["environment"] = environment }
                mcp[id] = local
            }
        }
        guard !mcp.isEmpty else { return [:] }
        let rootObject: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "mcp": mcp,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: rootObject, options: [.sortedKeys]),
              let json = String(data: jsonData, encoding: .utf8)
        else { return [:] }
        return ["OPENCODE_CONFIG_CONTENT": json]
    }

    private static func stringArray(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }

    private static func stringMap(_ value: Any?) -> [String: String] {
        var result: [String: String] = [:]
        for (key, item) in (value as? [String: Any] ?? [:]) {
            if let text = item as? String { result[key] = text }
        }
        return result
    }

    // Earlier builds wrote `gemini-settings.json` for Antigravity; `writeAll` cleans up stale copies.
    private static let legacyGeminiSettingsURL = MCPPaths.directory.appendingPathComponent("gemini-settings.json")

    private static func write(_ value: JSONValue, to url: URL) {
        MCPPaths.writePrivate(value.data(pretty: true), to: url)
    }

    private static func serversPresent(in url: URL, key: String) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let parsed = JSONValue.parse(data),
              let object = parsed[key]?.object, !object.isEmpty
        else { return false }
        return true
    }
}
