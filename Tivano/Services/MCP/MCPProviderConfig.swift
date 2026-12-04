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

    static func acpServers(_ servers: [MCPResolvedServer], allowsHTTP: Bool) -> (servers: JSONValue, skipped: [String]) {
        guard !servers.isEmpty else { return (.array([]), []) }
        var out: [JSONValue] = []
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
        for server in servers.sorted(by: { $0.id < $1.id }) {
            if server.isRemote {
                let url = server.url ?? ""
                let sortedKeys = server.headers.keys.sorted()
                if allowsHTTP {
                    let headerList = sortedKeys.map { key in
                        JSONValue.object(["name": .string(key), "value": .string(server.headers[key] ?? "")])
                    }
                    out.append(.object([
                        "type": .string("http"),
                        "name": .string(server.id),
                        "url": .string(url),
                        "headers": .array(headerList),
                    ]))
                } else {
                    guard let resolved = resolveCommand("npx") else {
                        skipped.append(server.id)
                        continue
                    }
                    var args: [JSONValue] = [.string("-y"), .string("mcp-remote"), .string(url)]
                    var envList: [JSONValue] = []
                    // mcp-remote expands ${NAME} in --header values from its own
                    // environment, so secrets ride in env instead of the server's args.
                    for (index, key) in sortedKeys.enumerated() {
                        let name = "MCP_HEADER_\(index)"
                        args += [.string("--header"), .string("\(key): ${\(name)}")]
                        envList.append(.object(["name": .string(name), "value": .string(server.headers[key] ?? "")]))
                    }
                    out.append(.object([
                        "name": .string(server.id),
                        "command": .string(resolved.path),
                        "args": .array(args),
                        "env": .array(envList),
                    ]))
                }
            } else {
                guard let resolved = resolveCommand(server.command ?? "") else {
                    skipped.append(server.id)
                    continue
                }
                let envList = server.env.keys.sorted().map { key in
                    JSONValue.object(["name": .string(key), "value": .string(server.env[key] ?? "")])
                }
                out.append(.object([
                    "name": .string(server.id),
                    "command": .string(resolved.path),
                    "args": .array(server.args.map(JSONValue.string)),
                    "env": .array(envList),
                ]))
            }
        }
        return (.array(out), skipped)
    }

    static func acpServers(allowsHTTP: Bool) async -> (servers: JSONValue, skipped: [String]) {
        acpServers(await MCPServerSnapshot.ready(), allowsHTTP: allowsHTTP)
    }

    static func writeAll(_ servers: [MCPResolvedServer]) {
        // Remove obsolete provider config files left by earlier versions.
        try? FileManager.default.removeItem(at: MCPPaths.directory.appendingPathComponent("codex.json"))
        try? FileManager.default.removeItem(at: MCPPaths.directory.appendingPathComponent("copilot.json"))
        if servers.isEmpty {
            try? FileManager.default.removeItem(at: MCPPaths.claudeConfigURL)
            return
        }
        write(claude(servers), to: MCPPaths.claudeConfigURL)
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
        guard var object = codex(MCPServerSnapshot.current)["mcp_servers"]?.object, !object.isEmpty
        else { return nil }
        // With servers connected in Settings they are the only ones the session sees, so the user's own Codex servers are switched off for this session by name.
        // (`enabled = false` is a config override, the file itself is never touched.)
        for name in codexUserServerNames() where object[name] == nil {
            object[name] = .object(["enabled": .bool(false)])
        }
        return .object(object)
    }

    static func claudeConfigPath() -> String? {
        let path = MCPPaths.claudeConfigURL.path
        guard !MCPServerSnapshot.current.isEmpty,
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        return path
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
        let current = MCPServerSnapshot.current
        guard !current.isEmpty else { return [] }
        let json = copilot(current).compactString
        let ids = Set(current.map(\.id))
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
        let current = MCPServerSnapshot.current
        guard !current.isEmpty else { return [:] }
        var mcp: [String: Any] = [:]
        for server in current {
            if server.isRemote {
                var remote: [String: Any] = [
                    "type": "remote",
                    "url": server.url ?? "",
                    "enabled": true,
                ]
                if !server.headers.isEmpty { remote["headers"] = server.headers }
                mcp[server.id] = remote
            } else {
                guard let command = server.command, !command.isEmpty else { continue }
                var local: [String: Any] = [
                    "type": "local",
                    "command": [command] + server.args,
                    "enabled": true,
                ]
                if !server.env.isEmpty { local["environment"] = server.env }
                mcp[server.id] = local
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

    private static func write(_ value: JSONValue, to url: URL) {
        MCPPaths.writePrivate(value.data(pretty: true), to: url)
    }
}
