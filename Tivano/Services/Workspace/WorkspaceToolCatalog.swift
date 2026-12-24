import Foundation

/// Definitions and strict argument parsing for the workspace coordinator's 11 MCP tools.
enum WorkspaceToolCatalog {
    struct ParseError: LocalizedError, Hashable, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    struct Tool: Hashable, Sendable {
        let name: String
        let description: String
        let inputSchema: JSONValue
        let readOnlyHint: Bool

        /// Tool definition for MCP `tools/list`.
        var mcpJSON: JSONValue {
            [
                "name": .string(name),
                "description": .string(description),
                "inputSchema": inputSchema,
                "annotations": [
                    "readOnlyHint": .bool(readOnlyHint),
                    "destructiveHint": false,
                    "openWorldHint": false,
                ],
            ]
        }

        /// Tool definition for the Tivano Code runtime `open_session.mcpTools`.
        var runtimeJSON: JSONValue {
            [
                "name": .string(name),
                "description": .string(description),
                "inputSchema": inputSchema,
            ]
        }
    }

    static let tools: [Tool] = {
        let string: JSONValue = ["type": "string"]
        func stringField(_ description: String) -> JSONValue {
            ["type": "string", "description": .string(description)]
        }
        func stringArray(_ description: String? = nil) -> JSONValue {
            var schema: [String: JSONValue] = ["type": "array", "items": string]
            if let description { schema["description"] = .string(description) }
            return .object(schema)
        }
        func objectSchema(properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
            [
                "type": "object",
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": false,
            ]
        }

        return [
            Tool(
                name: "dispatch_task",
                description: "Give one self-contained piece of work to a worker. The worker sees only this brief, never this conversation.",
                inputSchema: objectSchema(
                    properties: [
                        "title": stringField("What it is for, in the user's words"),
                        "repo": stringField("Exact project name from the workspace"),
                        "brief": stringField("Goal, constraints and what the user decided"),
                        "done_when": stringField("Checkable result"),
                        "role": stringField("One of the listed worker roles; omit for the default"),
                        "after": stringArray("Task ids that must finish before this task starts"),
                    ],
                    required: ["title", "repo", "brief", "done_when"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "continue_task",
                description: "Send more instructions to an existing task.",
                inputSchema: objectSchema(
                    properties: [
                        "task_id": string,
                        "message": string,
                    ],
                    required: ["task_id", "message"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "stop_task",
                description: "Stop work on a task; its files stay in its own copy.",
                inputSchema: objectSchema(
                    properties: ["task_id": string],
                    required: ["task_id"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "undo_task",
                description: "Take everything a task landed back out of the project. To drop only part of it, use continue_task.",
                inputSchema: objectSchema(
                    properties: ["task_id": string],
                    required: ["task_id"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "list_tasks",
                description: "Current state of every task.",
                inputSchema: objectSchema(),
                readOnlyHint: true
            ),
            Tool(
                name: "read_task",
                description: "Read a task's brief, latest report, changed files and check result.",
                inputSchema: objectSchema(
                    properties: ["task_id": string],
                    required: ["task_id"]
                ),
                readOnlyHint: true
            ),
            Tool(
                name: "read_decisions",
                description: "Look up what the user decided earlier.",
                inputSchema: objectSchema(
                    properties: ["query": string]
                ),
                readOnlyHint: true
            ),
            Tool(
                name: "answer_question",
                description: "Answer a worker's question from what the user already decided.",
                inputSchema: objectSchema(
                    properties: [
                        "question_id": string,
                        "answer": string,
                        "basis": stringField("Which earlier words of the user this answer rests on"),
                    ],
                    required: ["question_id", "answer", "basis"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "ask_user",
                description: "Ask the user one question only they can decide.",
                inputSchema: objectSchema(
                    properties: [
                        "question": string,
                        "options": stringArray(),
                    ],
                    required: ["question"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "propose_action",
                description: "Propose something that leaves this Mac (push, publish, send, deploy). The user must press the button.",
                inputSchema: objectSchema(
                    properties: [
                        "kind": ["type": "string", "enum": .array(WorkspaceAction.Kind.allCases.map { JSONValue.string($0.rawValue) })],
                        "repo": string,
                        "summary": string,
                        "command": stringField("The exact shell command the app runs in the project's folder after approval; omit for push"),
                    ],
                    required: ["kind", "repo", "summary"]
                ),
                readOnlyHint: false
            ),
            Tool(
                name: "remember",
                description: "Keep a lasting preference the user stated.",
                inputSchema: objectSchema(
                    properties: ["text": string],
                    required: ["text"]
                ),
                readOnlyHint: false
            ),
        ]
    }()

    static let toolNames: Set<String> = Set(tools.map(\.name))
    static let mcpToolsList: [JSONValue] = tools.map(\.mcpJSON)
    static let runtimeToolsList: [JSONValue] = tools.map(\.runtimeJSON)

    private static let orderedNames: String = tools.map(\.name).joined(separator: ", ")

    /// Strictly validates and parses a coordinator tool invocation.
    static func parse(name: String, arguments: JSONValue) throws -> WorkspaceToolCall {
        guard toolNames.contains(name) else {
            throw ParseError(message: "Unknown tool '\(name)'. Use one of: \(orderedNames).")
        }
        guard let args = arguments.object else {
            throw ParseError(message: "Arguments for '\(name)' must be a JSON object.")
        }

        func rejectUnknown(allowed: Set<String>) throws {
            let unknown = args.keys.filter { !allowed.contains($0) }.sorted()
            guard unknown.isEmpty else {
                let list = unknown.joined(separator: ", ")
                if allowed.isEmpty {
                    throw ParseError(message: "Unknown field(s) for '\(name)': \(list). This tool takes no arguments.")
                }
                let valid = allowed.sorted().joined(separator: ", ")
                throw ParseError(message: "Unknown field(s) for '\(name)': \(list). Allowed fields: \(valid).")
            }
        }

        func requiredString(_ key: String) throws -> String {
            guard let raw = args[key] else {
                throw ParseError(message: "Missing required field '\(key)' for '\(name)'; provide a non-empty string.")
            }
            guard let text = raw.string else {
                throw ParseError(message: "Field '\(key)' for '\(name)' must be a string.")
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                throw ParseError(message: "Field '\(key)' for '\(name)' must not be empty.")
            }
            return value
        }

        func optionalString(_ key: String) throws -> String? {
            guard let raw = args[key] else { return nil }
            guard let text = raw.string else {
                throw ParseError(message: "Field '\(key)' for '\(name)' must be a string (omit it if unused).")
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                throw ParseError(message: "Field '\(key)' for '\(name)' must not be empty (omit it if unused).")
            }
            return value
        }

        func optionalStringArray(_ key: String) throws -> [String] {
            guard let raw = args[key] else { return [] }
            guard let items = raw.array else {
                throw ParseError(message: "Field '\(key)' for '\(name)' must be an array of strings (omit it if unused).")
            }
            var result: [String] = []
            result.reserveCapacity(items.count)
            for (index, item) in items.enumerated() {
                guard let text = item.string else {
                    throw ParseError(message: "Item \(index) of '\(key)' for '\(name)' must be a string.")
                }
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else {
                    throw ParseError(message: "Item \(index) of '\(key)' for '\(name)' must not be empty.")
                }
                result.append(value)
            }
            return result
        }

        switch name {
        case "dispatch_task":
            try rejectUnknown(allowed: ["title", "repo", "brief", "done_when", "role", "after"])
            return .dispatchTask(
                title: try requiredString("title"),
                repo: try requiredString("repo"),
                brief: try requiredString("brief"),
                doneWhen: try requiredString("done_when"),
                role: try optionalString("role"),
                after: try optionalStringArray("after")
            )

        case "continue_task":
            try rejectUnknown(allowed: ["task_id", "message"])
            return .continueTask(
                task: try requiredString("task_id"),
                message: try requiredString("message")
            )

        case "stop_task":
            try rejectUnknown(allowed: ["task_id"])
            return .stopTask(task: try requiredString("task_id"))

        case "undo_task":
            try rejectUnknown(allowed: ["task_id"])
            return .undoTask(task: try requiredString("task_id"))

        case "list_tasks":
            try rejectUnknown(allowed: [])
            return .listTasks

        case "read_task":
            try rejectUnknown(allowed: ["task_id"])
            return .readTask(task: try requiredString("task_id"))

        case "read_decisions":
            try rejectUnknown(allowed: ["query"])
            return .readDecisions(query: try optionalString("query"))

        case "answer_question":
            try rejectUnknown(allowed: ["question_id", "answer", "basis"])
            return .answerQuestion(
                question: try requiredString("question_id"),
                answer: try requiredString("answer"),
                basis: try requiredString("basis")
            )

        case "ask_user":
            try rejectUnknown(allowed: ["question", "options"])
            return .askUser(
                question: try requiredString("question"),
                options: try optionalStringArray("options")
            )

        case "propose_action":
            try rejectUnknown(allowed: ["kind", "repo", "summary", "command"])
            let rawKind = try requiredString("kind")
            guard let kind = WorkspaceAction.Kind(rawValue: rawKind) else {
                let choices = WorkspaceAction.Kind.allCases.map(\.rawValue).joined(separator: ", ")
                throw ParseError(message: "Field 'kind' for 'propose_action' must be one of: \(choices).")
            }
            return .proposeAction(
                kind: kind,
                repo: try requiredString("repo"),
                summary: try requiredString("summary"),
                command: try optionalString("command")
            )

        case "remember":
            try rejectUnknown(allowed: ["text"])
            return .remember(text: try requiredString("text"))

        default:
            throw ParseError(message: "Unknown tool '\(name)'. Use one of: \(orderedNames).")
        }
    }
}
