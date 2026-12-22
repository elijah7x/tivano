import Foundation

/// Completion notifications let a stopped turn stop waiting without cancelling its diffs.
@MainActor
final class CommandDiffCompletion {
    var isFinished = false
    var observers: [UUID: () -> Void] = [:]

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        let callbacks = Array(observers.values)
        observers.removeAll()
        for callback in callbacks { callback() }
    }
}

@MainActor
final class CommandDiffWait {
    private let id = UUID()
    private var pending: [CommandDiffCompletion] = []
    private var remaining = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?

    func wait(for completions: [CommandDiffCompletion]) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            pending = completions.filter { !$0.isFinished }
            remaining = pending.count
            guard remaining > 0 else { finish(); return }
            for completion in pending {
                completion.observers[id] = { [weak self] in
                    guard let self, self.continuation != nil else { return }
                    self.remaining -= 1
                    if self.remaining == 0 { self.finish() }
                }
            }
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                self?.finish()
            }
        }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        for completion in pending { completion.observers.removeValue(forKey: id) }
        pending.removeAll()
        timer?.cancel()
        timer = nil
        continuation.resume()
    }
}
