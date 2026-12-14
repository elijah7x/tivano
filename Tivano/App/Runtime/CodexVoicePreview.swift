import AppKit
import AVFoundation
import Foundation
import Observation
import OSLog

/// Loads Codex's account-level voice catalog on demand, syncs voice selection, and plays
/// short preview clips in Settings with zero idle overhead.
@MainActor
@Observable
final class CodexVoicePreviewController {
    /// Process-lifetime holder so closing Settings or switching pages keeps the loaded
    /// voice catalog and preview clip cache across visits while the fingerprint is unchanged.
    static let shared = CodexVoicePreviewController()

    private static let log = Logger(subsystem: "dev.tivano.Tivano", category: "voice-preview")
    private static let maxCachedClips = 16
    private static let maxPreviewBytes = 10_000_000
    /// Lets Settings finish its 0.14 s fade-in before spawning `codex app-server` on first open.
    private static let deferredLoadDelay: Duration = .milliseconds(180)

    private(set) var catalog: [CodexVoiceOption] = []
    private(set) var accountSelectedVoice: String?
    private(set) var supportsAccountSync = false
    private(set) var supportsPreview = false
    private(set) var isUnsupported = false
    private(set) var isLoadingCatalog = false
    private(set) var isLoadingPreview = false
    private(set) var isPlayingPreview = false
    private(set) var playingVoiceID: String?
    private(set) var statusMessage: String?

    @ObservationIgnored private var loadedFingerprint: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var isDeferredLoadPending = false
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var writeGeneration: UInt64 = 0
    @ObservationIgnored private var pendingVoiceWrite: String?
    @ObservationIgnored private var hasPendingVoiceChoice = false
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var playerDelegate: PreviewAudioPlayerDelegate?
    @ObservationIgnored private var audioCache: [URL: Data] = [:]
    @ObservationIgnored private var audioCacheOrder: [URL] = []
    @ObservationIgnored private var callStartObserver: NSObjectProtocol?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    @ObservationIgnored private var memoryPressureObserver: NSObjectProtocol?

    init() {
        callStartObserver = NotificationCenter.default.addObserver(
            forName: VoiceController.willStartNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.audioCache.removeAll()
                self?.audioCacheOrder.removeAll()
            }
        }
    }

    isolated deinit {
        loadTask?.cancel()
        writeTask?.cancel()
        previewTask?.cancel()
        player?.delegate = nil
        player?.stop()
        player = nil
        playerDelegate = nil
        if let callStartObserver { NotificationCenter.default.removeObserver(callStartObserver) }
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        if let memoryPressureObserver { NotificationCenter.default.removeObserver(memoryPressureObserver) }
    }

    /// Shows the preview pill button unless the installed Codex is known to lack preview support (< 0.176).
    var showsPreviewButton: Bool {
        if CaptureRun.isEnabled { return true }
        return !isUnsupported
    }

    func effectiveVoiceID(settingsVoice: String?) -> String? {
        if let saved = settingsVoice?.trimmed.nilIfEmpty {
            return saved
        }
        if supportsAccountSync {
            return accountSelectedVoice ?? catalog.first?.id
        }
        return nil
    }

    func previewURL(for voiceID: String?) -> URL? {
        guard let targetID = voiceID?.trimmed.nilIfEmpty ?? accountSelectedVoice ?? catalog.first?.id else {
            return nil
        }
        if let exact = catalog.first(where: { $0.id == targetID }) {
            return exact.previewURL
        }
        return catalog.first(where: { $0.id.caseInsensitiveCompare(targetID) == .orderedSame })?.previewURL
    }

    /// Loads the account voice catalog once per Codex executable, active account and spoken language.
    /// Pass `deferred: true` on page appear so the first probe starts after Settings finishes fading in.
    func loadCatalogIfNeeded(model: AppModel, deferred: Bool = false) {
        guard !CaptureRun.isEnabled else { return }
        if loadedFingerprint != nil,
           let executable = model.providers.executable(for: .codex) {
            let environment = model.providers.environment(for: .codex, includesMCP: false)
            let language = Self.preferredSpokenLanguage(for: model.settings.appLanguage)
            let fingerprint = Self.catalogFingerprint(executable: executable, environment: environment, spokenLanguage: language)
            if loadedFingerprint == fingerprint && !isLoadingCatalog && !isDeferredLoadPending {
                if statusMessage != nil {
                    statusMessage = nil
                }
                return
            }
        }
        if isLoadingCatalog {
            return
        }
        if isDeferredLoadPending {
            guard !deferred else { return }
            loadTask?.cancel()
            loadTask = nil
            isDeferredLoadPending = false
        }
        loadGeneration &+= 1
        let generation = loadGeneration
        loadTask?.cancel()
        if deferred {
            isDeferredLoadPending = true
            loadTask = Task { [weak self] in
                try? await Task.sleep(for: Self.deferredLoadDelay)
                guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
                self.isDeferredLoadPending = false
                await self.performCatalogLoad(model: model, generation: generation)
            }
        } else {
            loadTask = Task { [weak self] in
                await self?.performCatalogLoad(model: model, generation: generation)
            }
        }
    }

    /// Updates the local preference and syncs it to the signed-in Codex account when supported.
    func selectVoice(_ id: String?, model: AppModel) {
        let normalized = id?.trimmed.nilIfEmpty
        if statusMessage == nil,
           model.settings.codexVoice == normalized,
           (!supportsAccountSync || accountSelectedVoice == normalized) {
            return
        }
        stop()
        statusMessage = nil
        model.settings.codexVoice = normalized
        guard !CaptureRun.isEnabled else { return }
        guard supportsAccountSync else {
            if !isUnsupported {
                pendingVoiceWrite = normalized
                hasPendingVoiceChoice = true
                loadCatalogIfNeeded(model: model)
            }
            return
        }
        hasPendingVoiceChoice = false
        pendingVoiceWrite = nil
        guard let voice = normalized else { return }
        accountSelectedVoice = voice
        writeTask?.cancel()
        writeGeneration &+= 1
        let generation = writeGeneration
        writeTask = Task { [weak self] in
            await self?.persistVoiceSelection(voice, model: model, generation: generation)
        }
    }

    /// Starts playing the preview clip for the given voice, or stops active playback/loading.
    func togglePreview(for voiceID: String?, model: AppModel) {
        guard !CaptureRun.isEnabled else { return }
        if isPlayingPreview || isLoadingPreview {
            stop()
            return
        }
        if model.voice.isLive {
            statusMessage = AppText.localized("End the active voice call to preview voices.")
            return
        }
        statusMessage = nil
        playbackGeneration &+= 1
        let generation = playbackGeneration
        isLoadingPreview = true
        playingVoiceID = voiceID
        previewTask = Task { [weak self] in
            await self?.runPreview(for: voiceID, model: model, generation: generation)
        }
    }

    /// Immediately stops preview playback and releases the audio player.
    func stop() {
        playbackGeneration &+= 1
        previewTask?.cancel()
        previewTask = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        playerDelegate = nil
        isLoadingPreview = false
        isPlayingPreview = false
        playingVoiceID = nil
    }

    /// Cancels any in-flight or deferred catalog probe when the settings row disappears.
    func cancelPendingLoad() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        isDeferredLoadPending = false
        isLoadingCatalog = false
    }

    // MARK: - Loading & Persistence

    private func performCatalogLoad(model: AppModel, generation: UInt64) async {
        guard !CaptureRun.isEnabled else { return }
        isLoadingCatalog = true
        defer {
            if loadGeneration == generation {
                isLoadingCatalog = false
                loadTask = nil
            }
        }

        let initialSelection = model.settings.codexVoice
        let initialWrites = writeGeneration

        await model.providers.waitWhileCLIUpdating(.codex)
        guard !Task.isCancelled, loadGeneration == generation else { return }

        guard let executable = model.providers.executable(for: .codex) else {
            catalog = []
            accountSelectedVoice = nil
            supportsAccountSync = false
            supportsPreview = false
            isUnsupported = false
            loadedFingerprint = nil
            statusMessage = AppText.localized("Install Codex in Provider management to sync and preview voices.")
            return
        }

        let environment = model.providers.environment(for: .codex, includesMCP: false)
        let language = Self.preferredSpokenLanguage(for: model.settings.appLanguage)
        let fingerprint = Self.catalogFingerprint(executable: executable, environment: environment, spokenLanguage: language)
        if loadedFingerprint == fingerprint {
            return
        }

        do {
            let voiceSettings = try await CodexSession.readVoiceSettings(
                executable: executable,
                environment: environment,
                spokenLanguage: language
            )
            guard !Task.isCancelled, loadGeneration == generation else { return }

            guard let voiceSettings, !voiceSettings.voices.isEmpty else {
                applyLegacyFallback(fingerprint: fingerprint)
                return
            }

            let hasPreview = voiceSettings.voices.contains { $0.previewURL != nil }
            catalog = voiceSettings.voices
            accountSelectedVoice = voiceSettings.selected
            supportsAccountSync = true
            supportsPreview = hasPreview
            isUnsupported = !hasPreview
            loadedFingerprint = fingerprint
            statusMessage = nil

            if hasPendingVoiceChoice {
                let pending = pendingVoiceWrite
                hasPendingVoiceChoice = false
                pendingVoiceWrite = nil
                if let pending {
                    accountSelectedVoice = pending
                    if pending != voiceSettings.selected {
                        writeTask?.cancel()
                        writeGeneration &+= 1
                        let writeGen = writeGeneration
                        writeTask = Task { [weak self] in
                            await self?.persistVoiceSelection(pending, model: model, generation: writeGen)
                        }
                    }
                }
            } else if let selected = voiceSettings.selected,
               writeGeneration == initialWrites,
               model.settings.codexVoice == initialSelection {
                model.settings.codexVoice = selected
            }
            model.voice.syncVoices(voiceSettings.voices.map(\.id))
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, loadGeneration == generation else { return }
            if Self.isUnsupportedError(error) {
                applyLegacyFallback(fingerprint: fingerprint)
                return
            }
            catalog = []
            accountSelectedVoice = nil
            supportsAccountSync = false
            supportsPreview = false
            isUnsupported = false
            loadedFingerprint = nil
            Self.log.notice("failed to load Codex voice settings: \(error.localizedDescription, privacy: .public)")
            if Self.isChatGPTAuthError(error) {
                statusMessage = AppText.localized("Sign in to Codex with ChatGPT to sync and preview voices.")
            } else {
                statusMessage = AppText.localized("Could not load Codex voice settings.")
            }
        }
    }

    private func applyLegacyFallback(fingerprint: String) {
        hasPendingVoiceChoice = false
        pendingVoiceWrite = nil
        catalog = []
        accountSelectedVoice = nil
        supportsAccountSync = false
        supportsPreview = false
        isUnsupported = true
        loadedFingerprint = fingerprint
        statusMessage = nil
    }

    private func persistVoiceSelection(_ voice: String, model: AppModel, generation: UInt64) async {
        await model.providers.waitWhileCLIUpdating(.codex)
        guard !Task.isCancelled, writeGeneration == generation else { return }
        guard let executable = model.providers.executable(for: .codex) else {
            statusMessage = AppText.localized("Could not save your voice choice because Codex is unavailable.")
            return
        }
        let environment = model.providers.environment(for: .codex, includesMCP: false)
        do {
            try await CodexSession.writeVoiceSetting(executable: executable, environment: environment, voice: voice)
            guard !Task.isCancelled, writeGeneration == generation else { return }
            statusMessage = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, writeGeneration == generation else { return }
            Self.log.notice("failed to save Codex voice setting: \(error.localizedDescription, privacy: .public)")
            if Self.isChatGPTAuthError(error) {
                statusMessage = AppText.localized("Sign in to Codex with ChatGPT to sync voice changes.")
            } else {
                statusMessage = AppText.localized("Could not save your voice choice to your ChatGPT account.")
            }
        }
    }

    // MARK: - Preview Playback

    private func runPreview(for voiceID: String?, model: AppModel, generation: UInt64) async {
        if isDeferredLoadPending {
            cancelPendingLoad()
            loadGeneration &+= 1
            let loadGen = loadGeneration
            await performCatalogLoad(model: model, generation: loadGen)
            guard !Task.isCancelled, playbackGeneration == generation else { return }
        } else if catalog.isEmpty && !isUnsupported {
            if let existing = loadTask {
                await existing.value
            }
            guard !Task.isCancelled, playbackGeneration == generation else { return }
            if catalog.isEmpty && !isUnsupported {
                loadGeneration &+= 1
                let loadGen = loadGeneration
                await performCatalogLoad(model: model, generation: loadGen)
            }
            guard !Task.isCancelled, playbackGeneration == generation else { return }
        }

        let resolvedVoiceID = voiceID?.trimmed.nilIfEmpty ?? accountSelectedVoice ?? catalog.first?.id
        guard let previewURL = previewURL(for: resolvedVoiceID) else {
            isLoadingPreview = false
            isPlayingPreview = false
            playingVoiceID = nil
            if statusMessage == nil {
                statusMessage = isUnsupported
                    ? AppText.localized("Voice preview is not available in this Codex version.")
                    : AppText.localized("No preview audio is available for this voice.")
            }
            return
        }

        do {
            let data = try await fetchAudioData(from: previewURL)
            guard !Task.isCancelled, playbackGeneration == generation else { return }
            guard !model.voice.isLive else {
                stop()
                statusMessage = AppText.localized("End the active voice call to preview voices.")
                return
            }

            let audioPlayer = try AVAudioPlayer(data: data)
            let delegate = PreviewAudioPlayerDelegate { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handlePlaybackFinished(generation: generation)
                }
            }
            audioPlayer.delegate = delegate
            guard audioPlayer.prepareToPlay(), audioPlayer.play() else {
                throw PreviewPlaybackError.playbackFailed
            }
            player = audioPlayer
            playerDelegate = delegate
            isLoadingPreview = false
            isPlayingPreview = true
            playingVoiceID = resolvedVoiceID
            statusMessage = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, playbackGeneration == generation else { return }
            Self.log.notice("voice preview failed: \(error.localizedDescription, privacy: .public)")
            isLoadingPreview = false
            isPlayingPreview = false
            playingVoiceID = nil
            if error is URLError {
                statusMessage = AppText.localized("Could not download the voice preview. Check your network and try again.")
            } else {
                statusMessage = AppText.localized("Could not play the voice preview.")
            }
        }
    }

    private func fetchAudioData(from url: URL) async throws -> Data {
        if let cached = audioCache[url] {
            return cached
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PreviewPlaybackError.badResponse(http.statusCode)
        }
        guard !data.isEmpty, data.count <= Self.maxPreviewBytes else {
            throw PreviewPlaybackError.invalidAudio
        }
        cacheAudio(data, for: url)
        return data
    }

    private func cacheAudio(_ data: Data, for url: URL) {
        if audioCache[url] == nil {
            audioCacheOrder.append(url)
            if audioCacheOrder.count > Self.maxCachedClips {
                let evicted = audioCacheOrder.removeFirst()
                audioCache.removeValue(forKey: evicted)
            }
        }
        audioCache[url] = data
    }

    private func handlePlaybackFinished(generation: UInt64) {
        guard playbackGeneration == generation else { return }
        player?.delegate = nil
        player = nil
        playerDelegate = nil
        isLoadingPreview = false
        isPlayingPreview = false
        playingVoiceID = nil
    }

    // MARK: - Helpers

    private static func preferredSpokenLanguage(for appLanguage: AppLanguage) -> String? {
        switch appLanguage {
        case .simplifiedChinese, .traditionalChinese:
            return "zh"
        case .english:
            return "en"
        case .system, .japanese, .korean, .french:
            return CodexVoiceSettings.spokenLanguage(for: Bundle.main.preferredLocalizations + Locale.preferredLanguages)
        }
    }

    private static func catalogFingerprint(
        executable: URL,
        environment: [String: String],
        spokenLanguage: String?
    ) -> String {
        let codexHome = environment["CODEX_HOME"] ?? ""
        return "\(executable.path)|\(codexHome)|\(spokenLanguage ?? "")"
    }

    private static func isUnsupportedError(_ error: Error) -> Bool {
        if let rpc = error as? RPCError {
            if rpc.code == -32601 { return true }
            let lower = rpc.message.lowercased()
            if lower.contains("method not found") || lower.contains("unknown method") || lower.contains("not implemented") {
                return true
            }
        }
        return false
    }

    private static func isChatGPTAuthError(_ error: Error) -> Bool {
        if CodexSession.isAuthenticationProblem(error) { return true }
        let lower = TextCleanup.singleLine(error.localizedDescription, limit: 300).lowercased()
        return lower.contains("chatgpt")
            || lower.contains("sign in")
            || lower.contains("signed out")
            || lower.contains("unauthorized")
            || lower.contains("forbidden")
    }
}

private enum PreviewPlaybackError: Error {
    case badResponse(Int)
    case invalidAudio
    case playbackFailed
}

private final class PreviewAudioPlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let onFinish: @Sendable () -> Void

    init(onFinish: @escaping @Sendable () -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        onFinish()
    }
}
