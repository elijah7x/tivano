#if DEBUG
import AppKit
import SwiftUI

/// `--website-captures <folder> --model-picker-demo`: a chat with invented combos, model
/// groups and catalogues, to try the composer's model panel by hand. Nothing is read from
/// the real app and no provider is reached; the chat itself is the review demo's.
@MainActor
enum ModelPickerDemo {
    static var isRequested: Bool { CommandLine.arguments.contains("--model-picker-demo") }

    private static let opus = "opus"
    private static let sonnet = "sonnet"
    private static let haiku = "haiku"
    private static let astra = "gpt-6.3-astra"
    private static let astraMini = "gpt-6.3-astra-mini"
    private static let carbon = "gemini-4-carbon"
    private static let hydrogen = "gemini-4-hydrogen"
    private static let flash = "[\"deepseek-account\",\"deepseek-flash\"]"

    /// The model list and its groups, written before the app reads its settings.
    static func seed(_ defaults: UserDefaults) {
        let pins = [
            ModelPin(provider: .claude, modelID: opus),
            ModelPin(provider: .codex, modelID: astra),
            ModelPin(provider: .antigravity, modelID: carbon),
            ModelPin(provider: .claude, modelID: sonnet),
            ModelPin(provider: .antigravity, modelID: hydrogen),
            ModelPin(provider: .codex, modelID: astraMini),
            ModelPin(provider: .dsh, modelID: flash),
        ]
        let sections = [
            ModelSection(name: "主力", position: 0),
            ModelSection(name: "日常", position: 3),
            ModelSection(name: "轻快", position: 5),
        ]
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(pins) { defaults.set(data, forKey: "modelList") }
        if let data = try? encoder.encode(sections) { defaults.set(data, forKey: "modelSections") }
        defaults.set("system", forKey: "appearanceMode")
    }

    static func run(model: AppModel, threadID: UUID) async -> NSWindow {
        await model.bootstrap()
        model.settings.hasSeenHydraIntro = true
        model.settings.setEnabled(true, for: .dsh)
        let scale = ["low", "medium", "high", "xhigh", "max"]
        model.providers.updateCatalog([
            ModelOption(id: opus, name: "Opus 5.6", efforts: scale, defaultEffort: "medium", fastTier: "fast"),
            ModelOption(id: sonnet, name: "Sonnet 5.6", efforts: scale, defaultEffort: "high"),
            ModelOption(id: haiku, name: "Haiku 5.5"),
        ], for: .claude)
        model.providers.updateCatalog([
            ModelOption(id: astra, name: "GPT-6.3 Astra", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high", isDefault: true, fastTier: "priority"),
            ModelOption(id: astraMini, name: "GPT-6.3 Astra Mini", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
        ], for: .codex)
        model.providers.updateCatalog([
            ModelOption(id: flash, name: "V4.1 Flash", efforts: ["off", "low", "high", "max"], defaultEffort: "high"),
        ], for: .dsh)

        let combos = [
            pair("稳扎稳打", .claude, opus, "medium", .codex, astra, "high"),
            pair("精打细算", .claude, sonnet, "high", .dsh, flash, "low"),
            pair("长文档", .antigravity, carbon, "high", .antigravity, hydrogen, "medium"),
            pair("双倍专注", .codex, astra, "xhigh", .codex, astra, "medium"),
            pair("赶时间", .claude, haiku, nil, .codex, astraMini, "low"),
            pair(nil, .claude, opus, "high", .antigravity, hydrogen, "high"),
        ]
        for combo in combos { model.settings.addHydraPair(combo) }
        model.selectedThreadID = threadID
        model.enterHydraPair(combos[0], for: threadID)

        let window = WindowManager.shared.makeCaptureWindow(size: NSSize(width: 1280, height: 860))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        WindowManager.shared.adoptPreviewWindow(window)
        return window
    }

    private static func pair(
        _ name: String?, _ provider: ProviderKind, _ lead: String, _ leadEffort: String?,
        _ crewProvider: ProviderKind, _ crew: String, _ crewEffort: String
    ) -> HydraPair {
        var pair = HydraPair(provider: provider)
        pair.name = name
        pair.orchestratorModel = lead
        pair.orchestratorEffort = leadEffort
        pair.workerProvider = crewProvider == provider ? nil : crewProvider
        pair.workerModel = crew
        pair.workerEffort = crewEffort
        return pair
    }
}
#endif
