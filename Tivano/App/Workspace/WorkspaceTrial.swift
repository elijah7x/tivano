#if DEBUG
import Foundation

/// Drives the real workspace engine without a window: `--control-replay <folder>
/// --workspace-trial`. Commands are JSON files dropped into `<folder>/trial/in`, taken in the
/// order of their names; what the user would see and what the ledger holds is written to
/// `<folder>/trial/state.json`. Storage and settings are the replay folder's own.
@MainActor
enum WorkspaceTrial {
    static let isRequested = CaptureRun.isControlReplay && CommandLine.arguments.contains("--workspace-trial")

    static func run(_ model: AppModel) async {
        guard isRequested, let folder = CaptureRun.replayDirectory?.appendingPathComponent("trial", isDirectory: true) else { return }
        let inbox = folder.appendingPathComponent("in", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let center = model.workspaces
        var problems: [String] = []
        var last = Data()
        while true {
            let files = ((try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files {
                if let command = (try? Data(contentsOf: file)).flatMap(JSONValue.parse) {
                    do { try await perform(command, center: center, model: model) } catch { problems.append("\(file.lastPathComponent): \(error.localizedDescription)") }
                }
                try? FileManager.default.removeItem(at: file)
            }
            if let alert = model.alert {
                problems.append("alert: \(alert.title): \(alert.message)")
                model.alert = nil
            }
            let state = snapshot(center, model: model, problems: problems).data(pretty: true)
            if state != last {
                last = state
                try? state.write(to: folder.appendingPathComponent("state.json"), options: .atomic)
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private static func perform(_ command: JSONValue, center: WorkspaceCenter, model: AppModel) async throws {
        func text(_ key: String) -> String { command[key]?.string ?? "" }
        func pick(_ key: String) -> ChimeraPick? {
            guard let value = command[key], let provider = value["provider"]?.string.flatMap(ProviderKind.init(rawValue:)) else { return nil }
            return ChimeraPick(provider: provider, model: value["model"]?.string, effort: value["effort"]?.string)
        }
        func task() throws -> WorkspaceTask {
            guard let task = center.ledger.tasks.first(where: { $0.key == text("task") }) else { throw ShellError("no task \(text("task"))") }
            return task
        }
        guard let space = center.active.first else {
            guard text("do") == "create", let pick = pick("pick") else { throw ShellError("no workspace") }
            try await center.create(name: text("name"), folders: (command["folders"]?.array ?? []).compactMap(\.string).map { URL(fileURLWithPath: $0) }, pick: pick)
            return
        }
        switch text("do") {
        case "say":
            model.runtime(for: space.mainThreadID).draft = ComposerDraft(text: text("text"), attachments: [])
            center.send(in: space.id)
        case "tell":
            guard let threadID = try task().threadID else { throw ShellError("no chat yet") }
            let runtime = model.runtime(for: threadID)
            runtime.draft = ComposerDraft(text: text("text"), attachments: [])
            if runtime.phase == .idle { runtime.send() } else { runtime.interruptAndSend() }
        case "answer":
            guard let question = center.pendingQuestion(in: space.id) else { throw ShellError("no question") }
            center.answer(question.id, with: command["option"]?.int.map { question.options[$0] } ?? text("text"))
        case "approve": center.approve(center.proposedActions(in: space.id).map(\.id))
        case "decline": center.decline(center.proposedActions(in: space.id).map(\.id))
        case "stop": center.stop(try task().id)
        case "resume": center.resume(try task().id)
        case "undo": center.undo(try task().id)
        case "move": if let pick = pick("pick") { center.setModel(pick, for: try task().id) }
        case "main": if let pick = pick("pick") { model.stageProviderSwitch(space.mainThreadID) { $0.provider = pick.provider; $0.model = pick.model; $0.effort = pick.effort } }
        case "role":
            var preset = ChimeraPreset(name: text("name"), specialty: text("prompt"), pick: pick("pick"))
            preset.backup = pick("backup")
            model.settings.chimeraPresets.append(preset)
        case "delete": await center.delete(space.id)
        default: throw ShellError("unknown command \(text("do"))")
        }
    }

    private static func snapshot(_ center: WorkspaceCenter, model: AppModel, problems: [String]) -> JSONValue {
        var result: [String: JSONValue] = ["loaded": .bool(center.isLoaded), "failure": center.failure.map(JSONValue.string) ?? .null, "problems": .array(problems.map(JSONValue.string))]
        result["ready"] = .array(ProviderKind.allCases.filter { model.providers.status($0).isInstalled }.map { .string($0.rawValue) })
        guard let space = center.active.first else { return .object(result) }
        let runtime = model.runtime(for: space.mainThreadID)
        let entries = Dictionary(runtime.entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func words(_ id: String) -> String {
            switch entries[id]?.unobservedItem.content {
            case .user(let message): message.text
            case .assistant(let message): message.text
            default: ""
            }
        }
        result["thinking"] = .bool(center.isThinking(space.id))
        result["session"] = model.thread(space.mainThreadID)?.providerSessionID.map(JSONValue.string) ?? .null
        result["handed"] = space.handedSessionID.map(JSONValue.string) ?? .null
        result["rows"] = .array(center.rows(in: space.id).map { row in
            switch row {
            case .user(let id): ["user": .string(words(id))]
            case .coordinator(let id): ["coordinator": .string(words(id))]
            case .tasks(_, let ids): ["tasks": .array(ids.compactMap { center.task($0) }.map { .string($0.key) })]
            }
        })
        result["turns"] = .array(runtime.turns.map { .string($0.status.rawValue) })
        result["notices"] = .array(runtime.entries.compactMap { if case .notice(let notice) = $0.unobservedItem.content { .string(notice.message) } else { nil } })
        result["tasks"] = .array(center.tasks(in: space.id).reversed().map { task in
            let change = center.change(of: task.id)
            let chat = task.threadID.map { model.runtime(for: $0) }
            return [
                "key": .string(task.key), "title": .string(task.title), "repo": .string(center.repo(task.repoID)?.name ?? ""),
                "state": .string(task.state.rawValue), "look": .string("\(center.look(of: task))"), "note": task.note.map(JSONValue.string) ?? .null,
                "role": task.roleName.map(JSONValue.string) ?? .null, "model": .string(center.label(task.pick)), "modelNote": task.modelNote.map(JSONValue.string) ?? .null,
                "report": task.report.map(JSONValue.string) ?? .null, "nudges": .int(task.nudges), "copy": task.copyPath.map(JSONValue.string) ?? .null,
                "change": change.map { .string("\($0.state.rawValue) check=\($0.checkCommand ?? "-") passed=\($0.checkPassed.map(String.init) ?? "-") files=\($0.files.joined(separator: ","))") } ?? .null,
                "turns": .int(chat?.turns.count ?? 0),
                "notices": .array((chat?.entries ?? []).compactMap { if case .notice(let notice) = $0.unobservedItem.content { .string(notice.message) } else { nil } }),
            ]
        })
        result["questions"] = .array(center.ledger.questions.map { question in
            ["key": .string(question.key), "text": .string(question.text), "options": .array(question.options.map(JSONValue.string)), "audience": .string(question.audience.rawValue),
             "purpose": .string(question.purpose.rawValue), "open": .bool(question.isOpen), "answer": question.answer.map(JSONValue.string) ?? .null, "by": question.answeredBy.map { .string($0.rawValue) } ?? .null]
        })
        result["actions"] = .array(center.ledger.actions.map { ["key": .string($0.key), "kind": .string($0.kind.rawValue), "state": .string($0.state.rawValue), "summary": .string($0.summary), "command": $0.command.map(JSONValue.string) ?? .null, "result": $0.result.map(JSONValue.string) ?? .null] })
        result["events"] = .array(center.ledger.events.map { .string("\($0.deliveredAt == nil ? "waiting" : "told") \($0.kind.rawValue): \($0.text)") })
        return .object(result)
    }
}
#endif
