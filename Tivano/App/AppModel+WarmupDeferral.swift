import Foundation

extension AppModel {
    /// What a "wait for the workspace" answer depended on, and when it was given. Typing
    /// asks on every keystroke (`ThreadRuntime.warmSession`); with the answer still standing,
    /// the keystroke does not scan every runtime's checkout again. One chat is typed in at a
    /// time, so one answer is kept.
    struct WarmupDeferral {
        var threadID: UUID
        var activeTaskThreadIDs: Set<UUID>
        var projectID: UUID?
        var worktreePath: String?
        var hasControlWorkspace: Bool
        var hasStartedTurn: Bool
        var turnsEmpty: Bool
        var workspaceMode: WorkspaceMode
        var checkedAt: ContinuousClock.Instant

        func matches(
            activeTaskThreadIDs: Set<UUID>,
            thread: ChatThread,
            turnsEmpty: Bool,
            workspaceMode: WorkspaceMode
        ) -> Bool {
            threadID == thread.id
                && self.activeTaskThreadIDs == activeTaskThreadIDs
                && projectID == thread.projectID
                && worktreePath == thread.worktreePath
                && hasControlWorkspace == (thread.controlWorkspace != nil)
                && hasStartedTurn == thread.hasStartedTurn
                && self.turnsEmpty == turnsEmpty
                && self.workspaceMode == workspaceMode
        }
    }

    /// Whether a chat's warm-up waits for the workspace (`shouldDeferWarmupForWorkspace`).
    /// A "wait" stands for up to a second while nothing it depends on changes; a "go" is
    /// never reused, so the warm-up starts as soon as the check would let it.
    func warmupWaitsForWorkspace(_ thread: ChatThread, turnsEmpty: Bool) -> Bool {
        let now = ContinuousClock.now
        let workspaceMode = settings.defaultWorkspaceMode
        if let lastWarmupDeferral,
           lastWarmupDeferral.checkedAt.duration(to: now) < .seconds(1),
           lastWarmupDeferral.matches(
               activeTaskThreadIDs: activeTaskThreadIDs,
               thread: thread,
               turnsEmpty: turnsEmpty,
               workspaceMode: workspaceMode
           ) {
            return true
        }
        if shouldDeferWarmupForWorkspace(thread, turnsEmpty: turnsEmpty) {
            lastWarmupDeferral = WarmupDeferral(
                threadID: thread.id,
                activeTaskThreadIDs: activeTaskThreadIDs,
                projectID: thread.projectID,
                worktreePath: thread.worktreePath,
                hasControlWorkspace: thread.controlWorkspace != nil,
                hasStartedTurn: thread.hasStartedTurn,
                turnsEmpty: turnsEmpty,
                workspaceMode: workspaceMode,
                checkedAt: now
            )
            return true
        }
        if lastWarmupDeferral?.threadID == thread.id { lastWarmupDeferral = nil }
        return false
    }
}
