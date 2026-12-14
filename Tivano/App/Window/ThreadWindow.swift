import AppKit

final class ThreadWindow: DCDisplayCycleGuardedWindow {
    var escapeSettings: (() -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
           event.modifierFlags.intersection(KeyChord.allowedModifiers).isEmpty,
           !(firstResponder is NSText), escapeSettings?() == true {
            return
        }
        super.sendEvent(event)
    }
}
