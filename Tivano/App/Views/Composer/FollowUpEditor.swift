import SwiftUI

/// Edits a queued follow-up in place. The text and files being edited live on the thread
/// (`ThreadRuntime.followUpEdit`), not here, so the editor closing with the thread and
/// opening again later shows the edit exactly as it was left.
struct FollowUpEditor: View {
    @Bindable var edit: PromptEdit
    let runtime: ThreadRuntime
    @State private var composerController = ComposerController()

    var body: some View {
        PromptEditor(
            title: "Edit follow-up",
            text: $edit.text,
            attachments: $edit.attachments,
            controller: composerController,
            onSubmit: save,
            onCancel: cancel
        ) {
        } actions: {
            Button("Cancel", role: .cancel, action: cancel)
                .chromeGlassButtonStyle()
            Button("Save", action: save)
                .chromeGlassButtonStyle(prominent: true)
                .disabled(edit.isEmpty)
        }
    }

    private func save() {
        composerController.commitPendingText()
        guard !edit.isEmpty else { return }
        runtime.updateFollowUp(edit.id, text: edit.text, attachments: edit.attachments)
        runtime.followUpEdit = nil
    }

    private func cancel() {
        runtime.followUpEdit = nil
    }
}
