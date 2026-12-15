import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Object is the chat's `UUID`, asking that chat's composer input to take keyboard focus.
    static let composerFocusRequest = Notification.Name("TivanoComposerFocusRequest")
}

extension AppControlService {
    func appendDraft(_ request: ControlDraftAppend, app: AppModel) async throws -> UUID {
        let text = try Self.validatedDraftText(request.text)
        guard request.source.utf8.count <= 256 else { throw ControlFailure(code: .bounds, detail: "source_too_long") }
        guard let id = request.threadID ?? app.selectedThreadID else { throw ControlFailure(code: .notFound, detail: "no_selected_thread") }
        let files = try Self.validatedDraftAttachments(request.attachments, room: draftRoom(id, app: app))
        // Every attachment is copied into Tivano's storage, off the main actor, before the draft
        // changes: a copy that fails rejects the request instead of leaving the text short
        // of an attachment it lists.
        let imported = await Task.detached(priority: .userInitiated) { files.map { Storage.importSource(.file($0)) } }.value
        let attachments = imported.compactMap { $0 }
        do {
            guard attachments.count == files.count else { throw ControlFailure(code: .invalidRequest, detail: "attachment_unreadable") }
            // The chat, its composer and its free slots may have changed during the copy.
            let room = try draftRoom(id, app: app)
            guard attachments.count <= room else { throw ControlFailure(code: .bounds, detail: "attachment_room=\(room)") }
            let runtime = app.runtime(for: id)
            var draft = runtime.draft
            draft.text = Self.joinedDraftText(draft.text, text)
            draft.attachments += attachments
            // One assignment: the text never shows, or goes out, without its attachments.
            runtime.draft = draft
        } catch {
            for attachment in attachments { try? FileManager.default.removeItem(at: attachment.url) }
            throw error
        }
        if request.activate ?? true { revealDraft(id, app: app) }
        return id
    }

    /// The free attachment slots in an ordinary chat's composer draft. A rejection here
    /// leaves no trace: it neither touches a draft nor starts a runtime.
    private func draftRoom(_ id: UUID, app: AppModel) throws -> Int {
        let thread = try requireOrdinaryThread(id, app: app, requireReady: false)
        let runtime = app.existingRuntime(for: thread.id)
        // While the user edits an already-sent message, the composer holds that message rather than the draft.
        guard runtime?.messageEdit == nil else { throw ControlFailure(code: .busy, detail: "editing_message") }
        return max(0, min(LocalControl.maxDraftAttachments, Storage.attachmentLimit) - (runtime?.draft.attachments.count ?? 0))
    }

    private func revealDraft(_ id: UUID, app: AppModel) {
        WindowManager.shared.hideSettings()
        WindowManager.shared.showMain()
        app.openThread(id)
        // RootView leaves the voice stage only when the selection
        // changes; a chat that was already selected needs it done here.
        app.voice?.setStageOpen(false)
        // Switching chats mounts the target composer on the next UI update pass, so defer the focus request by one tick.
        DispatchQueue.main.async { NotificationCenter.default.post(name: .composerFocusRequest, object: id) }
    }

    nonisolated static func validatedDraftText(_ text: String) throws -> String {
        guard text.utf8.count <= LocalControl.maxText else {
            throw ControlFailure(code: .bounds, detail: "text_too_long")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ControlFailure(code: .invalidRequest, detail: "empty_text")
        }
        // External apps cannot stage slash commands via a draft, matching direct turn submission.
        guard !trimmed.hasPrefix("/") else {
            throw ControlFailure(code: .invalidRequest, detail: "slash_command")
        }
        return trimmed
    }

    /// Appends `addition` to `existing` (separated by a blank line when `existing` has
    /// non-whitespace content) and ends with a newline so the user can type right below it.
    nonisolated static func joinedDraftText(_ existing: String, _ addition: String) -> String {
        var head = existing
        while head.last?.isWhitespace == true { head.removeLast() }
        return head.isEmpty ? addition + "\n" : head + "\n\n" + addition + "\n"
    }

    nonisolated static func validatedDraftAttachments(_ paths: [String], room: Int) throws -> [URL] {
        // All or nothing: never truncate the tail when free attachment slots are insufficient.
        guard paths.count <= room else {
            throw ControlFailure(code: .bounds, detail: "attachment_room=\(room)")
        }
        var resolved: [URL] = []
        resolved.reserveCapacity(paths.count)
        for path in paths {
            guard path.hasPrefix("/") else {
                throw ControlFailure(code: .invalidRequest, detail: "attachment_not_absolute")
            }
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]) else {
                throw ControlFailure(code: .invalidRequest, detail: "attachment_missing")
            }
            guard values.isRegularFile == true else {
                throw ControlFailure(code: .invalidRequest, detail: "attachment_not_file")
            }
            let maxBytes: Int
            if let contentType = values.contentType, contentType.conforms(to: .image) {
                maxBytes = LocalControl.maxDraftAttachmentBytes
            } else if let contentType = values.contentType, contentType.conforms(to: .movie) {
                maxBytes = LocalControl.maxDraftVideoAttachmentBytes
            } else {
                throw ControlFailure(code: .invalidRequest, detail: "attachment_not_image")
            }
            guard let fileSize = values.fileSize, fileSize <= maxBytes else {
                throw ControlFailure(code: .bounds, detail: "attachment_too_large")
            }
            resolved.append(url)
        }
        return resolved
    }
}
