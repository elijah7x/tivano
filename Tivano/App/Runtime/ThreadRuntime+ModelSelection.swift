import Foundation

extension ThreadRuntime {
    /// Whether the active thread's model accepts image attachments.
    var supportsImages: Bool {
        guard let thread else { return false }
        let modelOption = app?.providers.model(thread.model, for: thread.provider)
        return modelOption?.supportsVision ?? thread.provider.supportsImages
    }

    /// Codex takes fast mode per turn as a service tier; models without a fast tier send none.
    func serviceTier(for thread: ChatThread) -> String? {
        guard thread.provider == .codex,
              let tier = app?.providers.model(thread.model, for: thread.provider)?.fastTier else { return nil }
        return thread.fastMode ? tier : "default"
    }

    /// A thread with no model yet takes the provider's default, so the session launches
    /// with the model the app would show.
    func ensureModel(_ thread: ChatThread) async {
        guard let app, thread.model == nil || thread.provider == .dsh else { return }
        await app.providers.loadCatalog(thread.provider)
        if let selected = thread.model {
            if let model = app.providers.model(selected, for: thread.provider), model.id != selected {
                app.updateThread(threadID) {
                    guard $0.model == selected else { return }
                    $0.model = model.id
                }
            }
            return
        }
        if let model = app.providers.defaultModel(for: thread.provider) {
            app.updateThread(threadID) {
                guard $0.model == nil else { return }
                $0.model = model.id
                $0.effort = $0.effort ?? model.defaultEffort
            }
        }
    }
}
