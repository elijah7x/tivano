// Appended to a copy of the native CLI with only its final entry-point call removed.
// Parsing is exercised directly; ControlClient is never constructed.
extension CLI {
    static func parserChecks() throws {
        let ticket = ControlTicket(instance: UUID())
        let thread = UUID()
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
            guard condition() else { throw ControlFailure(code: .internalError, detail: label) }
            count += 1; print("PASS \(label)")
        }
        func parse(_ values: [String]) throws -> ControlCommand {
            var args = try Arguments(values)
            let result = try command(&args, ticket: ticket)
            try args.finished()
            return result
        }
        func rejects(_ values: [String], _ label: String) throws {
            do { _ = try parse(values) } catch let failure as ControlFailure {
                guard [.invalidRequest, .bounds].contains(failure.code) else { throw failure }
                count += 1; print("PASS \(label)"); return
            }
            throw ControlFailure(code: .internalError, detail: label)
        }
        guard case .create(let create) = try parse(["create", "--workspace", "local", "--provider", "codex"]) else { throw ControlFailure(code: .internalError) }
        try check(create.projectID == nil && create.workspace == .local && create.ticket == ticket, "create parser requires explicit scope/provider without cwd inheritance")
        try check(create.hydra == nil, "create leaves Hydra unspecified by default")
        guard case .create(let hydraOn) = try parse(["create", "--workspace", "local", "--provider", "codex", "--hydra", "on"]) else { throw ControlFailure(code: .internalError) }
        try check(hydraOn.hydra == true, "create accepts Hydra on")
        guard case .create(let hydraOff) = try parse(["create", "--workspace", "local", "--provider", "codex", "--hydra", "off"]) else { throw ControlFailure(code: .internalError) }
        try check(hydraOff.hydra == false, "create accepts Hydra off")
        try rejects(["create", "--workspace", "local", "--provider", "codex", "--hydra", "yes"], "create rejects invalid Hydra values")
        try rejects(["create", "--provider", "codex"], "workspace is mandatory")
        try rejects(["create", "--workspace", "local"], "provider is mandatory")
        guard case .submit(let send) = try parse(["send", thread.uuidString, "--text", "text with spaces", "--continuation", "providerSession"]) else { throw ControlFailure(code: .internalError) }
        try check(send.threadID == thread && send.text == "text with spaces" && send.continuation == .providerSession, "send parser preserves explicit text and exact continuation")
        try rejects(["send", thread.uuidString, "--text", String(repeating: "界", count: LocalControl.maxText / 3 + 1)], "send text has a UTF-8 byte bound")
        try rejects(["send", thread.uuidString], "send requires explicit text or bounded stdin")
        try rejects(["history", thread.uuidString, "--limit", "51"], "history page limit is bounded")
        try rejects(["settings", "set", "externalControlEnabled", "true"], "CLI cannot grant its own permission")
        try rejects(["settings", "set", "alphaEnabled", "true"], "CLI cannot enable Alpha")
        try rejects(["settings", "set", "performanceMode", "true"], "removed performanceMode key rejects")
        try rejects(["settings", "set", "antiSlopEnabled", "false"], "removed antiSlopEnabled key rejects")
        try rejects(["settings", "set", "showsSkylight", "false"], "renamed showsSkylight key rejects")
        try rejects(["settings", "set", "weatherWindow", "yes"], "boolean settings reject invalid values")
        try rejects(["settings", "set", "textGeneration", "unknown"], "textGeneration rejects invalid enums")
        try rejects(["settings", "set", "textGeneration", "antigravity"], "textGeneration rejects unsupported provider")
        for (raw, expected) in [
            ("automatic", ControlTextGeneration.automatic),
            ("claude", .claude),
            ("codex", .codex),
            ("grok", .grok),
            ("pi", .pi),
            ("off", .off),
        ] {
            guard case .settingsSet(let textGeneration) = try parse(["settings", "set", "textGeneration", raw]) else { throw ControlFailure(code: .internalError) }
            try check(textGeneration.key == .textGeneration && textGeneration.value == .textGeneration(expected), "textGeneration accepts \(raw)")
        }
        guard case .settingsSet(let setting) = try parse(["settings", "set", "weatherWindow", "false"]) else { throw ControlFailure(code: .internalError) }
        try check(setting.key == .weatherWindow && setting.value == .bool(false), "allowlisted settings use typed values")
        try rejects(["info", "--socket", "/tmp/arbitrary"], "CLI has no arbitrary socket override")
        try rejects(["info", "--stdin"], "stdin is accepted only for text submission")
        try rejects(["providers", "--login", "codex"], "CLI has no provider login surface")
        try rejects(["send", thread.uuidString, "--text", "one", "--text", "two"], "duplicate flags reject")
        try check(ControlTicket(ticket.string) == ticket, "operation tickets round-trip with instance/ID/issuance")
        guard case .operation(let query) = try parse(["operation", ticket.string]) else { throw ControlFailure(code: .internalError) }
        try check(query == ticket, "operation query preserves old instance rather than rewriting ticket")
        guard case .threads(let threads) = try parse(["threads", "--archive", "archived", "--role", "head", "--affiliation", "missing_project", "--search", "metadata"]) else { throw ControlFailure(code: .internalError) }
        try check(threads.archive == .archived && threads.role == .head && threads.affiliation == .missing_project, "thread filters remain typed and explicit")
        #if TIVANO_PREVIEW
        try check(edition == .preview, "Preview CLI edition is compiled, not selected by an external flag")
        #elseif DEBUG
        try check(edition == .dev, "Dev CLI edition is compiled, not selected by an external flag")
        #else
        try check(edition == .release, "Release CLI edition is compiled, not selected by an external flag")
        #endif

        // Agent run v1.1 CLI option parsing.
        func rejectsAgent(_ values: [String], _ label: String) throws {
            do {
                _ = try parseAgentRunOptions(values)
            } catch let error as AgentCLIError where error.code == .bad_request {
                count += 1; print("PASS \(label)"); return
            }
            throw ControlFailure(code: .internalError, detail: label)
        }
        let minimalAgent = try parseAgentRunOptions(["--cwd", "/tmp/work"])
        try check(
            minimalAgent.cwd == "/tmp/work"
                && minimalAgent.model == nil
                && minimalAgent.session == nil
                && minimalAgent.systemPrompt == nil
                && minimalAgent.addDirs.isEmpty
                && !minimalAgent.allowShell
                && !minimalAgent.strictSession,
            "agent run defaults keep v1.1 flags off"
        )
        let fullAgent = try parseAgentRunOptions([
            "--json",
            "--cwd", "/tmp/work",
            "--model", "claude/sonnet",
            "--session", "sess-1",
            "--system-prompt", "Follow workspace conventions.",
            "--add-dir", "/tmp/dir-a",
            "--add-dir", "/tmp/dir-b",
            "--allow-shell",
            "--strict-session",
        ])
        try check(
            fullAgent.cwd == "/tmp/work"
                && fullAgent.model == "claude/sonnet"
                && fullAgent.session == "sess-1"
                && fullAgent.systemPrompt == "Follow workspace conventions."
                && fullAgent.addDirs == ["/tmp/dir-a", "/tmp/dir-b"]
                && fullAgent.allowShell
                && fullAgent.strictSession,
            "agent run parses --system-prompt, repeatable --add-dir, --allow-shell, and --strict-session"
        )
        try rejectsAgent(["--cwd", "/tmp/work", "--system-prompt"], "agent run rejects missing --system-prompt value")
        try rejectsAgent(["--cwd", "/tmp/work", "--system-prompt", "--allow-shell"], "agent run rejects flag token as --system-prompt value")
        try rejectsAgent(["--cwd", "/tmp/work", "--system-prompt", "a", "--system-prompt", "b"], "agent run rejects duplicate --system-prompt")
        try rejectsAgent(["--cwd", "/tmp/work", "--add-dir"], "agent run rejects missing --add-dir value")
        try rejectsAgent(["--cwd", "/tmp/work", "--add-dir", "--strict-session"], "agent run rejects flag token as --add-dir value")
        try rejectsAgent(["--cwd", "/tmp/work", "--allow-shell", "--allow-shell"], "agent run rejects duplicate --allow-shell")
        try rejectsAgent(["--cwd", "/tmp/work", "--strict-session", "--strict-session"], "agent run rejects duplicate --strict-session")
        print("CLI PARSER CHECKS COMPLETE: \(count)")
    }
}

try CLI.parserChecks()
