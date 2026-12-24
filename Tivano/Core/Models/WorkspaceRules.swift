import Foundation

/// The workspace's decisions that need no app, no model and no Git, so a check can cover them.
enum WorkspaceRules {
    /// Workers at work at the same time, over all workspaces.
    static let maxRunning = 4
    /// Automatic nudges a task gets (failed check, conflict, missing result) before it stops.
    static let maxNudges = 3
    /// Times the coordinator may send one task on before the user has to be asked.
    static let maxRounds = 5
    /// Tasks the coordinator may dispatch without another word of the user's.
    static let maxDispatches = 20

    /// The queued tasks that can start now, in the order they were given.
    static func startable(_ tasks: [WorkspaceTask], repos: [WorkspaceRepo], limit: Int = maxRunning) -> [UUID] {
        let running = tasks.filter { $0.state == .running }
        var room = limit - running.count
        // Without Git there are no copies: one task at a time works in the folder itself.
        let shared = Dictionary(repos.filter { !$0.isGit }.map { ($0.id, PathIdentity.resolved($0.path)) }, uniquingKeysWith: { a, _ in a })
        var occupied = Set(tasks.filter { $0.state == .running || $0.state == .landing }.compactMap { shared[$0.repoID] })
        var result: [UUID] = []
        for task in tasks.filter({ $0.state == .queued }).sorted(by: { ($0.createdAt, $0.number) < ($1.createdAt, $1.number) }) {
            guard room > 0 else { break }
            guard isReady(task, among: tasks) else { continue }
            if let folder = shared[task.repoID] {
                guard occupied.insert(folder).inserted else { continue }
            }
            result.append(task.id)
            room -= 1
        }
        return result
    }

    /// Whether everything the task waits for is done.
    static func isReady(_ task: WorkspaceTask, among tasks: [WorkspaceTask]) -> Bool {
        waitingFor(task, among: tasks).isEmpty
    }

    /// The tasks it still waits for.
    static func waitingFor(_ task: WorkspaceTask, among tasks: [WorkspaceTask]) -> [WorkspaceTask] {
        tasks.filter { $0.workspaceID == task.workspaceID && task.after.contains($0.number) && $0.state != .done }
    }

    /// The check to run, or nil when the worker named none, or one that cannot fail.
    static func realCheck(_ command: String?) -> String? {
        guard let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else { return nil }
        let proves = command.split(whereSeparator: { "\n;&|".contains($0) }).contains { part in
            // The program itself, behind variables, wrappers and brackets.
            let words = part.split(whereSeparator: { $0.isWhitespace || "(){}".contains($0) }).map { ($0.split(separator: "/").last.map(String.init) ?? String($0)).lowercased() }
            let wrappers: Set<String> = ["env", "command", "exec", "time", "nohup", "!"]
            guard let word = words.first(where: { !$0.contains("=") && !wrappers.contains($0) }) else { return false }
            return !["true", ":", "echo", "printf", "exit", "cd", "pwd", "ls", "cat", "none", "a", "sleep", "export", "set", "source", "."].contains(word)
        }
        guard proves, !command.hasSuffix("|| true"), !command.hasSuffix("; true"), !command.hasSuffix("|| :") else { return nil }
        return command
    }

    /// Text that no build or test covers lands without a question.
    static func isTextOnly(_ files: [String]) -> Bool {
        !files.isEmpty && files.allSatisfy { ["md", "markdown", "txt", "rst", "adoc"].contains(($0 as NSString).pathExtension.lowercased()) }
    }

    /// A project's name in its workspace: the folder's, with its parent when that is taken.
    static func repoName(for path: String, taken: [String]) -> String {
        let used = Set(taken.map { $0.lowercased() })
        let parts = path.split(separator: "/").map(String.init)
        let base = parts.last ?? path
        if !used.contains(base.lowercased()) { return base }
        if parts.count > 1 {
            let longer = parts.suffix(2).joined(separator: "/")
            if !used.contains(longer.lowercased()) { return longer }
        }
        return (2...).lazy.map { "\(base) \($0)" }.first { !used.contains($0.lowercased()) } ?? base
    }

    /// How long the coordinator waits before it hears of an event. Several that arrive together
    /// make one turn, and reports are held while other work is still going on.
    static func wakeDelay(for kind: WorkspaceEvent.Kind, othersAtWork: Bool) -> TimeInterval {
        switch kind {
        case .answered, .question: 1
        case .failed, .actionResult: 4
        default: othersAtWork ? 90 : 4
        }
    }

    /// The end of a check's output, whole lines only.
    static func tail(_ output: String, limit: Int = 6_000) -> String {
        guard output.count > limit else { return output }
        let end = output.suffix(limit)
        return "…\n" + (end.firstIndex(of: "\n").map { String(end[end.index(after: $0)...]) } ?? String(end))
    }
}
