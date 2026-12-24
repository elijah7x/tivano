import AppKit
import SwiftUI

/// Native Colophon About settings page: live update header, unified full-width release notes
/// stream, quiet update preferences and credits trays, and the Keepsakes showcase.
struct VersionSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let checker = UpdateChecker.shared
    private let progress = UpdateInstallProgress.shared
    private let whatsNew = WhatsNew.shared

    @State private var isTotemHovering = false
    @State private var isReleaseNotesExpanded = false
    @State private var showingInstalledNotes = false
    @State private var isPreferencesExpanded = false
    @State private var isCreditsExpanded = false
    @State private var keepsakeOverlayShown = false
    @State private var celebration: Task<Void, Never>?
    @State private var digest = UpdateReleaseNotesDigest(sections: [])

    private static let shownBlockers = 5

    #if DEBUG
    private enum DevDemoPhase: Equatable, Sendable {
        case upToDate
        case checking
        case available
        case downloading(Double)
        case ready
        case justUpdated
    }

    private static let hasPreviewAvailableUpdateFlag = CommandLine.arguments.contains("--preview-available-update")

    private static let devDemoAvailableUpdate: AvailableUpdate = {
        let notes = """
        ## English

        ### New features
        - Redesigned the Version page with a cardless Colophon layout and unified full-width release notes.
        - Added minimalist inline category filtering so long releases read cleanly without popovers.

        ### Refinements
        - Merged update channel and automatic update settings into a single quiet disclosure tray.
        - Unified version identity, live update status, and the primary action into one header without duplicate top-bar pills.

        ### Bug fixes
        - Fixed release notes remaining collapsed after an upgrade when the old banner was dismissed.
        - Fixed background update status flickering briefly when switching update channels.

        ## 简体中文

        ### 新功能
        - 全新设计「版本」设置页，采用克制无框的 Colophon 版式与通栏发行说明阅读流。
        - 新增轻量内联分类筛选栏，无需弹出浮层即可顺畅阅读完整更新内容。

        ### 优化改进
        - 将更新通道与自动更新偏好合并进单一安静折叠托盘，减少界面噪音。
        - 整合应用标识、实时更新状态与操作按钮，移除顶栏重复的版本与状态胶囊。

        ### 问题修复
        - 修复升级后忽略旧横幅时更新内容保持折叠的问题。
        - 修复切换更新通道时后台更新状态短暂闪烁的问题。
        """
        return AvailableUpdate(
            version: "3.5.0",
            tag: "v3.5.0",
            downloadURL: URL(string: "https://github.com/elijah7x/tivano/releases/download/v3.5.0/Tivano-3.5.0.dmg")!,
            size: 46_800_000,
            sha256: "0000000000000000000000000000000000000000000000000000000000000000",
            notes: notes,
            releasedAt: Date.now.addingTimeInterval(-3 * 3600),
            pageURL: URL(string: "https://github.com/elijah7x/tivano/releases/tag/v3.5.0")!,
            isPrerelease: false
        )
    }()

    private static let devDemoInstalledVersion = "3.4.2"

    private static let devDemoInstalledNotesMarkdown = """
    ## English

    ### Bug fixes
    - Long chats no longer lose replies or append them onto earlier turns when an agent restarts its session and reuses a previous message or tool ID. Recycled tool calls also clear prior tool metadata so approvals never inherit an earlier read-only step.

    ### Refinements
    - The floating sub-agent panel header now groups the team count and menu arrow inside a soft trailing pill, keeping the count visually distinct from the active model's name.

    ## 简体中文

    ### 问题修复
    - 长对话中智能体切换或重启会话并复用早先的消息或工具编号时，本轮回复与工具记录不再消失或误拼到历史轮次末尾。复用的工具调用也会同步清空旧缓存，避免审批沿用前一次只读步骤的属性。

    ### 优化改进
    - 子代理悬浮面板顶栏将团队数量与下拉箭头收进右侧柔雾微签，不再与当前模型名连成一体引起误读。
    """

    @MainActor private static var cachedDevDemoInstalledDigest: (language: String, digest: UpdateReleaseNotesDigest)?
    @MainActor private static var cachedDevDemoUpdateDigest: (language: String, digest: UpdateReleaseNotesDigest)?

    @MainActor
    private static func devDemoInstalledDigest(language: String) -> UpdateReleaseNotesDigest {
        if let cached = cachedDevDemoInstalledDigest, cached.language == language {
            return cached.digest
        }
        let selected = UpdateReleaseNotesDigest.selectedNotes(devDemoInstalledNotesMarkdown, language: language)
        let parsed = UpdateReleaseNotesDigest.parse(selected)
        cachedDevDemoInstalledDigest = (language, parsed)
        return parsed
    }

    @MainActor
    private static func devDemoUpdateDigest(language: String) -> UpdateReleaseNotesDigest {
        if let cached = cachedDevDemoUpdateDigest, cached.language == language {
            return cached.digest
        }
        let selected = UpdateReleaseNotesDigest.selectedNotes(devDemoAvailableUpdate.notes, language: language)
        let parsed = UpdateReleaseNotesDigest.parse(selected)
        cachedDevDemoUpdateDigest = (language, parsed)
        return parsed
    }

    @State private var devDemoPhase: DevDemoPhase = VersionSettingsPage.hasPreviewAvailableUpdateFlag ? .available : .upToDate
    @State private var devDemoInstalledSimulatedVersion: String?
    @State private var devDemoTask: Task<Void, Never>?
    #endif

    private struct InstalledNotesContent {
        let version: String
        let isUnread: Bool
        let isRealWhatsNew: Bool
        let summary: String
        let sections: [ReleaseNotesSectionItem]
        let versionCount: Int
        let oldestIncludedVersion: String?
    }

    private var isDevDemoMode: Bool {
        #if DEBUG
        !AppInfo.allowsAppUpdates
        #else
        false
        #endif
    }

    private var showsRealWhatsNew: Bool {
        #if DEBUG
        if isDevDemoMode && devDemoInstalledSimulatedVersion != nil {
            return false
        }
        #endif
        return whatsNew.hasContent
    }

    private var isDevDemoDownloading: Bool {
        #if DEBUG
        if isDevDemoMode, case .downloading = devDemoPhase { return true }
        #endif
        return false
    }

    private var isDevDemoReady: Bool {
        #if DEBUG
        if isDevDemoMode, devDemoPhase == .ready { return true }
        #endif
        return false
    }

    private var showsUpdateControls: Bool {
        AppInfo.allowsAppUpdates || CaptureRun.previewsAppUpdates || isDevDemoMode
    }

    private var effectiveUpdate: AvailableUpdate? {
        #if DEBUG
        if isDevDemoMode {
            switch devDemoPhase {
            case .available, .downloading, .ready:
                return Self.devDemoAvailableUpdate
            case .upToDate, .checking, .justUpdated:
                return nil
            }
        }
        #endif
        return checker.updateAvailable ? checker.update : nil
    }

    private var isReadyToInstall: Bool {
        #if DEBUG
        if isDevDemoMode {
            return devDemoPhase == .available || devDemoPhase == .ready
        }
        #endif
        return (BackgroundUpdateStatus.isReady || (!BackgroundUpdateStatus.isDownloading && effectiveUpdate != nil))
            && !progress.showsProgressUI
    }

    private var showsInstallBlockers: Bool {
        guard !isDevDemoDownloading else { return false }
        return (BackgroundUpdateStatus.isReady || effectiveUpdate != nil)
            && model.hasActiveTurns
            && !progress.showsProgressUI
    }

    private var hasInstalledReleaseNotes: Bool {
        whatsNew.hasContent || isDevDemoMode
    }

    private var showsReleaseNotesSection: Bool {
        effectiveUpdate != nil || hasInstalledReleaseNotes
    }

    private var toggleAnimation: Animation? {
        reduceMotion ? nil : Chrome.panelSlide
    }

    var body: some View {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        let selectedUpdateNotes = UpdateReleaseNotesDigest.selectedNotes(
            effectiveUpdate?.notes,
            language: language
        )

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                colophonHeaderSection

                VStack(alignment: .leading, spacing: 10) {
                    if showsReleaseNotesSection {
                        releaseNotesSection(
                            selectedUpdateNotes: selectedUpdateNotes ?? "",
                            language: language
                        )
                    }

                    if showsUpdateControls {
                        updatePreferencesSection
                    }

                    creditsSection
                }
            }
            .opacity(keepsakeOverlayShown ? 0 : 1)
            .allowsHitTesting(!keepsakeOverlayShown)
            .accessibilityHidden(keepsakeOverlayShown)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.5), value: keepsakeOverlayShown)

            ChromeSection(title: "Keepsakes") {
                KeepsakesSettingsPage()
            }
            .padding(.top, 32)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onPreferenceChange(KeepsakeOverlayPreference.self) { keepsakeOverlayShown = $0 }
        .onAppear {
            model.updateTaskSleepPrevention()
            if effectiveUpdate != nil || (showsRealWhatsNew && whatsNew.isUnread) {
                isReleaseNotesExpanded = true
            }
        }
        .task {
            guard !isDevDemoMode else { return }
            if progress.consumePendingCelebration() {
                startCelebrationSweep()
            }
            await checker.check()
        }
        .onChange(of: selectedUpdateNotes, initial: true) { _, notes in
            digest = UpdateReleaseNotesDigest.parse(notes)
        }
        .onChange(of: effectiveUpdate?.version) { _, version in
            if version != nil {
                isReleaseNotesExpanded = true
            } else {
                showingInstalledNotes = false
            }
        }
        .onChange(of: whatsNew.isUnread) { _, unread in
            if showsRealWhatsNew && unread && effectiveUpdate == nil {
                isReleaseNotesExpanded = true
            }
        }
        .onDisappear {
            celebration?.cancel()
            celebration = nil
            #if DEBUG
            devDemoTask?.cancel()
            devDemoTask = nil
            #endif
            progress.completeCelebration()
            if showsRealWhatsNew && whatsNew.isUnread && (effectiveUpdate == nil || showingInstalledNotes) {
                whatsNew.markSeen()
            }
        }
    }

    // MARK: - Layer 1: Colophon Identity & Unified Live Update Header

    private var colophonHeaderSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                ColophonTotem(
                    monochromeAsset: "FamilyTotemTivano",
                    colorAsset: "FamilyTotemTivanoColor",
                    size: 58,
                    isHovering: isTotemHovering
                )
                .onHover { hovering in
                    guard isTotemHovering != hovering else { return }
                    isTotemHovering = hovering
                }

                VStack(alignment: .leading, spacing: 5) {
                    identityTitleRow
                    liveStatusLine
                }

                Spacer(minLength: 12)

                if showsUpdateControls {
                    actionSlot
                }
            }

            if showsInstallBlockers {
                inlineBlockersTray
                    .padding(.top, 14)
            }
        }
        .padding(.bottom, 22)
    }

    private var displayedVersionText: String {
        #if DEBUG
        if isDevDemoMode, let simulated = devDemoInstalledSimulatedVersion {
            return simulated
        }
        #endif
        return AppInfo.version
    }

    private var identityTitleRow: some View {
        let channel = model.settings.updateChannel
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Tivano")
                .font(.ui(.title2, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
            Text(verbatim: displayedVersionText)
                .font(.ui(.callout).monospacedDigit())
                .foregroundStyle(Chrome.secondaryText)
            Text(verbatim: "(\(AppInfo.build))")
                .font(.ui(.subheadline).monospacedDigit())
                .foregroundStyle(Chrome.secondaryText.opacity(0.7))
            if channel != .stable {
                Text(verbatim: "·")
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText.opacity(0.45))
                    .accessibilityHidden(true)
                Text(verbatim: Chrome.localized(channel.title))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText.opacity(0.65))
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var liveStatusLine: some View {
        Group {
            #if DEBUG
            if isDevDemoMode {
                devDemoLiveStatusLine
            } else {
                realLiveStatusLine
            }
            #else
            realLiveStatusLine
            #endif
        }
        .font(.ui(.subheadline).monospacedDigit())
    }

    @ViewBuilder
    private var realLiveStatusLine: some View {
        if progress.isInstallRunning {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: Chrome.localized(installPhaseTitle))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                SlimUpdateProgressBar(target: progress.fractionTarget)
                    .frame(maxWidth: 180)
            }
        } else if progress.phase == .celebrating {
            VStack(alignment: .leading, spacing: 6) {
                statusDotLine(
                    color: Chrome.success,
                    text: String(format: Chrome.localized("Updated to %@"), AppInfo.version)
                )
                SlimUpdateProgressBar(
                    target: progress.fractionTarget,
                    response: reduceMotion ? 0.15 : 0.72,
                    minimumSpeed: 0.12
                )
                .frame(maxWidth: 180)
            }
        } else if BackgroundUpdateStatus.isDownloading {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: BackgroundUpdateStatus.message ?? Chrome.localized("Downloading update…"))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                IndeterminateSlimProgressBar()
                    .frame(maxWidth: 180)
            }
        } else if BackgroundUpdateStatus.isReady {
            let version = BackgroundUpdateStatus.readyVersion ?? effectiveUpdate?.version ?? ""
            statusDotLine(
                color: Chrome.success,
                text: String(format: Chrome.localized("Version %@ is ready to install"), version)
            )
        } else if let update = effectiveUpdate {
            statusDotLine(
                color: Chrome.accent,
                text: availableUpdateStatusText(for: update)
            )
        } else if checker.isChecking {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                Text(verbatim: Chrome.localized("Checking for updates…"))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
            }
        } else if let error = checker.lastError {
            statusDotLine(color: Chrome.warning, text: error, lineLimit: 2)
        } else if whatsNew.isUnread {
            statusDotLine(
                color: Chrome.success,
                text: String(format: Chrome.localized("Updated to %@"), whatsNew.displayVersion)
            )
        } else if let checkedAt = checker.lastCheckedAt {
            Text(verbatim: "\(Chrome.localized("Up to date")) · \(String(format: Chrome.localized("Checked %@"), checkedAt.formatted(.relative(presentation: .named))))")
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
        } else {
            Text(verbatim: Chrome.localized("Not checked yet"))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
        }
    }

    #if DEBUG
    @ViewBuilder
    private var devDemoLiveStatusLine: some View {
        switch devDemoPhase {
        case .upToDate:
            Text(verbatim: "\(Chrome.localized("Up to date")) · \(Chrome.localized("Checked just now"))")
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                Text(verbatim: Chrome.localized("Checking for updates…"))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
            }
        case .available:
            statusDotLine(
                color: Chrome.accent,
                text: availableUpdateStatusText(for: Self.devDemoAvailableUpdate)
            )
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: Chrome.localized(devDemoDownloadPhaseTitle(for: fraction)))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                DevDemoSlimProgressBar(fraction: fraction)
                    .frame(maxWidth: 180)
            }
        case .ready:
            statusDotLine(
                color: Chrome.success,
                text: String(format: Chrome.localized("Version %@ is ready to install"), Self.devDemoAvailableUpdate.version)
            )
        case .justUpdated:
            statusDotLine(
                color: Chrome.success,
                text: String(format: Chrome.localized("Updated to %@"), Self.devDemoAvailableUpdate.version)
            )
        }
    }

    private func devDemoDownloadPhaseTitle(for fraction: Double) -> String {
        if fraction < 0.12 { return "Preparing update…" }
        if fraction < 0.72 { return "Downloading update…" }
        if fraction < 0.90 { return "Verifying update…" }
        return "Installing update…"
    }
    #endif

    private func statusDotLine(color: Color, text: String, lineLimit: Int = 1) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
                .offset(y: -1)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit > 1)
        }
    }

    private var installPhaseTitle: String {
        switch progress.phase {
        case .preparing: "Preparing update…"
        case .downloading: "Downloading update…"
        case .verifying: "Verifying update…"
        case .staging: "Installing update…"
        case .handoff: "Restarting Tivano…"
        default: "Updating Tivano"
        }
    }

    private func availableUpdateStatusText(for update: AvailableUpdate) -> String {
        var parts = [String(format: Chrome.localized("Version %@ available"), update.version)]
        if let releasedAt = update.releasedAt {
            parts.append(releasedAt.formatted(date: .abbreviated, time: .omitted))
        }
        if let size = update.size {
            parts.append(ByteCountFormatStyle(style: .file).format(size))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var actionSlot: some View {
        #if DEBUG
        if isDevDemoMode {
            devDemoActionSlot
        } else {
            realActionSlot
        }
        #else
        realActionSlot
        #endif
    }

    @ViewBuilder
    private var realActionSlot: some View {
        if progress.isInstallRunning {
            UpdateProgressPercentLabel(target: progress.fractionTarget)
        } else if progress.phase == .celebrating {
            Image(systemName: "checkmark.circle.fill")
                .font(.ui(.body, weight: .medium))
                .foregroundStyle(Chrome.success)
                .frame(height: 29)
                .accessibilityHidden(true)
        } else if BackgroundUpdateStatus.isDownloading {
            VersionActionCapsuleButton(
                title: "Downloading…",
                prominentBlue: false,
                isDisabled: true
            ) {}
        } else if isReadyToInstall {
            HStack(spacing: 8) {
                VersionRecheckIconButton(isChecking: checker.isChecking) {
                    Task { await checker.check() }
                }
                VersionActionCapsuleButton(
                    title: BackgroundUpdateStatus.isReady ? "Restart now" : "Update & restart",
                    prominentBlue: true,
                    isDimmed: model.hasActiveTurns
                ) {
                    guard !model.hasActiveTurns else { return }
                    if BackgroundUpdateStatus.isReady {
                        AppUpdater.shared.restartToInstallStaged()
                    } else if let update = checker.update {
                        AppUpdater.shared.install(update)
                    }
                }
                .help(Text(verbatim: installActionHelp))
            }
        } else {
            VersionActionCapsuleButton(
                title: checker.isChecking ? "Checking…" : "Check for updates",
                prominentBlue: false,
                isDisabled: checker.isChecking
            ) {
                Task { await checker.check() }
            }
        }
    }

    #if DEBUG
    @ViewBuilder
    private var devDemoActionSlot: some View {
        switch devDemoPhase {
        case .upToDate:
            VersionActionCapsuleButton(
                title: "Check for updates",
                prominentBlue: false
            ) {
                runDevDemoCheck(findUpdate: true)
            }
        case .checking:
            VersionActionCapsuleButton(
                title: "Checking…",
                prominentBlue: false,
                isDisabled: true
            ) {}
        case .available:
            HStack(spacing: 8) {
                VersionRecheckIconButton(isChecking: false) {
                    runDevDemoCheck(findUpdate: false)
                }
                VersionActionCapsuleButton(
                    title: "Update & restart",
                    prominentBlue: true,
                    isDimmed: model.hasActiveTurns
                ) {
                    guard !model.hasActiveTurns else { return }
                    startDevDemoDownload()
                }
                .help(Text(verbatim: installActionHelp))
            }
        case .downloading(let fraction):
            let clamped = min(max(fraction, 0), 1)
            Text(verbatim: clamped.formatted(.percent.precision(.fractionLength(0))))
                .font(.ui(.subheadline, weight: .medium).monospacedDigit())
                .foregroundStyle(Chrome.secondaryText)
                .frame(height: 29)
        case .ready:
            HStack(spacing: 8) {
                VersionRecheckIconButton(isChecking: false) {
                    runDevDemoCheck(findUpdate: false)
                }
                VersionActionCapsuleButton(
                    title: "Restart now",
                    prominentBlue: true,
                    isDimmed: model.hasActiveTurns
                ) {
                    guard !model.hasActiveTurns else { return }
                    finishDevDemoRestart()
                }
                .help(Text(verbatim: installActionHelp))
            }
        case .justUpdated:
            VersionActionCapsuleButton(
                title: "Check for updates",
                prominentBlue: false
            ) {
                runDevDemoCheck(findUpdate: false)
            }
        }
    }
    #endif

    private var installActionHelp: String {
        if model.hasActiveTurns {
            return Chrome.localized(model.activeWorkIsLimitWait
                ? "Available once chats waiting for their usage limit have continued, or when you stop their wait"
                : "Available after running chats finish") + " " + Chrome.localized("The chats it is waiting on are listed below.")
        }
        if let message = BackgroundUpdateStatus.message {
            return message
        }
        return String(format: Chrome.localized("Installs Tivano %@ and relaunches"), effectiveUpdate?.version ?? "")
    }

    private var inlineBlockersTray: some View {
        let blockers = model.installBlockers()
        let waitsOnLimit = blockers.contains { $0.reason == "Waiting for its usage limit to reset" }
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: Chrome.localized(
                    (BackgroundUpdateStatus.isReady || isDevDemoReady)
                        ? "Restart now is available once these finish"
                        : "Update & restart is available once these finish"
                ))
                .font(.ui(.subheadline, weight: .medium))
                .foregroundStyle(Chrome.primaryText)
                if waitsOnLimit {
                    Text(verbatim: Chrome.localized("A relaunch would drop a usage-limit wait. Stop the wait from that chat's box to update now."))
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ForEach(Array(blockers.prefix(Self.shownBlockers).enumerated()), id: \.offset) { _, blocker in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: Chrome.localized(blocker.reason))
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.primaryText)
                            .lineLimit(1)
                        Text(verbatim: blocker.title)
                            .font(.ui(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let id = blocker.threadID {
                        Button("Open") {
                            model.selectedThreadID = id
                            SettingsNavigation.shared.dismiss()
                        }
                        .chromePillButton(.compact)
                    }
                }
            }

            if blockers.count > Self.shownBlockers {
                Text(verbatim: String(format: Chrome.localized("And %lld more"), blockers.count - Self.shownBlockers))
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(Chrome.overlay(0.034))
        }
    }

    // MARK: - Layer 2A: Unified Full-Width Release Notes Stream

    private func installedNotesContent(language: String) -> InstalledNotesContent? {
        #if DEBUG
        if isDevDemoMode, let simulated = devDemoInstalledSimulatedVersion {
            let updateDigest = Self.devDemoUpdateDigest(language: language)
            return InstalledNotesContent(
                version: simulated,
                isUnread: devDemoPhase == .justUpdated,
                isRealWhatsNew: false,
                summary: WhatsNewSummary.line(for: updateDigest),
                sections: ReleaseNotesSectionItem.from(digest: updateDigest),
                versionCount: 1,
                oldestIncludedVersion: nil
            )
        }
        #endif

        if whatsNew.hasContent {
            return InstalledNotesContent(
                version: whatsNew.displayVersion,
                isUnread: whatsNew.isUnread,
                isRealWhatsNew: true,
                summary: WhatsNewSummary.line(for: whatsNew),
                sections: ReleaseNotesSectionItem.from(whatsNew: whatsNew),
                versionCount: whatsNew.versionCount,
                oldestIncludedVersion: whatsNew.oldestIncludedVersion
            )
        }

        #if DEBUG
        if isDevDemoMode {
            let fallbackDigest = Self.devDemoInstalledDigest(language: language)
            return InstalledNotesContent(
                version: Self.devDemoInstalledVersion,
                isUnread: false,
                isRealWhatsNew: false,
                summary: WhatsNewSummary.line(for: fallbackDigest),
                sections: ReleaseNotesSectionItem.from(digest: fallbackDigest),
                versionCount: 1,
                oldestIncludedVersion: nil
            )
        }
        #endif

        return nil
    }

    @ViewBuilder
    private func releaseNotesSection(selectedUpdateNotes: String, language: String) -> some View {
        let installed = installedNotesContent(language: language)
        if effectiveUpdate != nil || installed != nil {
            let canSwitchNotes = effectiveUpdate != nil && installed != nil
            let displayingIncoming = effectiveUpdate != nil && (!showingInstalledNotes || installed == nil)
            let title: String = if displayingIncoming, let update = effectiveUpdate {
                String(format: Chrome.localized("What's new in %@"), update.version)
            } else if let installed {
                String(format: Chrome.localized(installed.isUnread ? "New in %@" : "What's new in %@"), installed.version)
            } else {
                ""
            }
            let summary: String = if displayingIncoming {
                WhatsNewSummary.line(for: digest)
            } else {
                installed?.summary ?? ""
            }
            let sections: [ReleaseNotesSectionItem] = if displayingIncoming {
                ReleaseNotesSectionItem.from(digest: digest)
            } else {
                installed?.sections ?? []
            }

            ColophonMistDisclosureTray(
                title: title,
                summary: summary,
                isExpanded: isReleaseNotesExpanded
            ) {
                let willCollapse = isReleaseNotesExpanded
                withAnimation(toggleAnimation) {
                    isReleaseNotesExpanded.toggle()
                }
                if willCollapse && !displayingIncoming && installed?.isRealWhatsNew == true && whatsNew.isUnread {
                    whatsNew.markSeen()
                }
            } content: {
                VStack(alignment: .leading, spacing: 14) {
                    ReleaseNotesStreamView(
                        sections: sections,
                        fallbackMarkdown: displayingIncoming ? selectedUpdateNotes : nil
                    )

                    releaseNotesFooter(
                        update: effectiveUpdate,
                        installed: installed,
                        displayingIncoming: displayingIncoming,
                        canSwitchNotes: canSwitchNotes
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func releaseNotesFooter(
        update: AvailableUpdate?,
        installed: InstalledNotesContent?,
        displayingIncoming: Bool,
        canSwitchNotes: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if displayingIncoming, let update {
                Text(verbatim: verificationSummary(for: update))
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let installed, installed.versionCount > 1, let oldest = installed.oldestIncludedVersion {
                Text(verbatim: String(localized: "Includes \(installed.versionCount) versions since \(oldest)"))
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText.opacity(0.75))
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            HStack(spacing: 14) {
                if canSwitchNotes, let update, let installed {
                    Button {
                        let leavingInstalled = !displayingIncoming
                        withAnimation(toggleAnimation) {
                            showingInstalledNotes.toggle()
                        }
                        if leavingInstalled && installed.isRealWhatsNew && whatsNew.isUnread {
                            whatsNew.markSeen()
                        }
                    } label: {
                        Text(verbatim: displayingIncoming
                            ? String(format: Chrome.localized(installed.isUnread ? "View new in %@" : "View %@ notes"), installed.version)
                            : String(format: Chrome.localized("Back to %@"), update.version)
                        )
                        .font(.ui(.subheadline, weight: .medium))
                        .foregroundStyle(Chrome.accent)
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                }

                if displayingIncoming, let update {
                    CircleGoTextLink(
                        title: "Release notes",
                        destination: update.pageURL,
                        help: "Open the release on GitHub"
                    )
                } else {
                    CircleGoTextLink(
                        title: "All release notes",
                        destination: UpdateChecker.projectURL.appending(path: "releases"),
                        help: "View all releases on GitHub"
                    )
                }
            }
        }
        .padding(.top, 2)
    }

    private func verificationSummary(for update: AvailableUpdate) -> String {
        let isStagedForThisUpdate: Bool = {
            #if DEBUG
            if isDevDemoMode {
                return devDemoPhase == .ready && update.version == Self.devDemoAvailableUpdate.version
            }
            #endif
            guard AppInfo.allowsAppUpdates else { return false }
            if case .ready(let stagedVersion) = AppUpdater.shared.autoUpdate {
                return stagedVersion == update.version
            }
            return false
        }()
        let hasChecksum = update.sha256 != nil
        let key: String = switch (isStagedForThisUpdate, hasChecksum) {
        case (true, true): "Signature & SHA-256 verified"
        case (true, false): "Signature verified"
        case (false, true): "Signed disk image · Signature & SHA-256 checked on install"
        case (false, false): "Signed disk image · Signature checked on install"
        }
        var parts = [Chrome.localized(key)]
        if let size = update.size {
            parts.append(ByteCountFormatStyle(style: .file).format(size))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Layer 2B: Merged Quiet Update Preferences

    private var updatePreferencesSection: some View {
        @Bindable var settings = model.settings
        let summary = "\(Chrome.localized(settings.autoUpdateEnabled ? "Automatic updates" : "Manual install")) · \(Chrome.localized(settings.updateChannel.title))"

        return ColophonMistDisclosureTray(
            title: Chrome.localized("Update preferences"),
            summary: summary,
            isExpanded: isPreferencesExpanded
        ) {
            withAnimation(toggleAnimation) {
                isPreferencesExpanded.toggle()
            }
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: Chrome.localized("Automatically update"))
                            .font(.ui(.body))
                            .foregroundStyle(Chrome.primaryText)
                        Text(verbatim: Chrome.localized(
                            settings.autoUpdateEnabled
                                ? "Downloads new versions in the background and installs them while you're away."
                                : "Still checks for updates in the background; you choose when to download and install."
                        ))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    SettingsSwitch(isOn: $settings.autoUpdateEnabled)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        Text(verbatim: Chrome.localized("Update channel"))
                            .font(.ui(.body))
                            .foregroundStyle(Chrome.primaryText)
                        Spacer(minLength: 12)
                        UpdateChannelSegmentControl(selection: $settings.updateChannel)
                            .accessibilityLabel(Text("Update channel"))
                    }
                    Text(verbatim: settings.updateChannel.detail(runningVersion: AppInfo.releaseVersion))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
        }
    }

    // MARK: - Layer 2C: Credits & Licenses

    private var creditsSection: some View {
        ColophonMistDisclosureTray(
            title: Chrome.localized("Credits & licenses"),
            summary: Chrome.localized("Droppy Code · Open-source notices"),
            isExpanded: isCreditsExpanded
        ) {
            withAnimation(toggleAnimation) {
                isCreditsExpanded.toggle()
            }
        } content: {
            CreditsDisclosureContent()
        }
    }

    // MARK: - Dev Demo Simulation (#if DEBUG)

    #if DEBUG
    private func runDevDemoCheck(findUpdate: Bool) {
        guard isDevDemoMode else { return }
        let shouldFindUpdate = findUpdate && devDemoInstalledSimulatedVersion == nil
        devDemoTask?.cancel()
        withAnimation(toggleAnimation) {
            devDemoPhase = .checking
            showingInstalledNotes = false
            if !shouldFindUpdate {
                isReleaseNotesExpanded = false
            }
        }
        devDemoTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            withAnimation(toggleAnimation) {
                if shouldFindUpdate {
                    devDemoPhase = .available
                    showingInstalledNotes = false
                    isReleaseNotesExpanded = true
                } else {
                    devDemoPhase = .upToDate
                    showingInstalledNotes = false
                    isReleaseNotesExpanded = false
                }
            }
            devDemoTask = nil
        }
    }

    private func startDevDemoDownload() {
        guard isDevDemoMode else { return }
        devDemoTask?.cancel()
        devDemoPhase = .downloading(0.02)
        let steps = 32
        let stepDurationMs = 50
        devDemoTask = Task { @MainActor in
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(stepDurationMs))
                guard !Task.isCancelled else { return }
                let t = Double(step) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                devDemoPhase = .downloading(eased)
            }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            withAnimation(toggleAnimation) {
                devDemoPhase = .ready
            }
            devDemoTask = nil
        }
    }

    private func finishDevDemoRestart() {
        guard isDevDemoMode else { return }
        devDemoTask?.cancel()
        devDemoTask = nil
        withAnimation(toggleAnimation) {
            devDemoInstalledSimulatedVersion = Self.devDemoAvailableUpdate.version
            devDemoPhase = .justUpdated
            showingInstalledNotes = false
            isReleaseNotesExpanded = true
        }
    }
    #endif

    // MARK: - Celebration sweep

    private func startCelebrationSweep() {
        celebration?.cancel()
        let reduceMotion = reduceMotion
        celebration = Task { @MainActor in
            let progress = UpdateInstallProgress.shared
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled, progress.phase == .celebrating else { return }
            progress.finishCelebrationSweep()
            if reduceMotion {
                Haptics.perform(.alignment)
                try? await Task.sleep(for: .milliseconds(900))
            } else {
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled else { return }
                Haptics.perform(.alignment)
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                Haptics.perform(.levelChange)
                try? await Task.sleep(for: .milliseconds(700))
            }
            guard !Task.isCancelled else { return }
            progress.completeCelebration()
        }
    }
}

// MARK: - Supporting controls

struct ColophonMistDisclosureTray<Content: View>: View {
    let title: String
    let summary: String
    let isExpanded: Bool
    let onToggle: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeaderHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(alignment: .center, spacing: 12) {
                    Text(verbatim: title)
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)

                    Spacer(minLength: 12)

                    if !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.secondaryText.opacity(isHeaderHovering ? 0.92 : 0.78))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Image(systemName: "chevron.right")
                        .font(.ui(.caption, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText.opacity(isHeaderHovering ? 0.95 : 0.65))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : Chrome.panelSlide, value: isExpanded)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                guard isHeaderHovering != hovering else { return }
                withAnimation(Chrome.hover) { isHeaderHovering = hovering }
            }
            .accessibilityValue(Text(verbatim: Chrome.localized(isExpanded ? "Expanded" : "Collapsed")))

            ChromeReveal(isExpanded: isExpanded) {
                content()
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
            }
            .clipped()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape
                .fill(Chrome.overlay(isHeaderHovering ? 0.048 : 0.032))
                .animation(Chrome.hover, value: isHeaderHovering)
        }
        .clipShape(shape)
    }
}

#if DEBUG
private struct DevDemoSlimProgressBar: View {
    let fraction: Double
    var trackHeight: CGFloat = 3

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = min(max(fraction, 0), 1)
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Chrome.overlay(0.10))
                if clamped > 0 {
                    Capsule(style: .continuous)
                        .fill(Chrome.accent)
                        .frame(width: max(trackHeight, width * CGFloat(clamped)))
                        .animation(reduceMotion ? nil : .linear(duration: 0.055), value: clamped)
                }
            }
        }
        .frame(height: trackHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Updating Tivano"))
        .accessibilityValue(Text(clamped.formatted(.percent.precision(.fractionLength(0)))))
    }
}
#endif

private struct VersionActionCapsuleButton: View {
    let title: String
    let prominentBlue: Bool
    var isDisabled = false
    var isDimmed = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let shape = Capsule(style: .continuous)
        Button(action: action) {
            let label = Text(verbatim: Chrome.localized(title))
                .font(.ui(size: 12.5, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(prominentBlue ? Color.white : Chrome.primaryText.opacity(isHovering && !isDisabled ? 1 : 0.92))
                .padding(.horizontal, prominentBlue ? 14 : 13)
                .frame(height: 29)
                .contentShape(shape)

            if prominentBlue {
                label.background {
                    shape
                        .fill(Chrome.blue)
                        .overlay {
                            shape
                                .fill(isHovering && !isDimmed && !isDisabled ? Color.white.opacity(0.10) : .clear)
                                .animation(Chrome.hover, value: isHovering)
                        }
                }
            } else {
                label.chromeGlassCapsule()
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled || isDimmed ? 0.45 : 1)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .pointerStyle(.default)
        .background { NoWindowDragArea() }
    }
}

private struct VersionRecheckIconButton: View {
    let isChecking: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if isChecking {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.ui(size: 12, weight: .medium))
                        .foregroundStyle(Chrome.primaryText.opacity(isHovering ? 0.96 : 0.72))
                }
            }
            .frame(width: 29, height: 29)
            .contentShape(Circle())
            .chromeGlassCircle()
        }
        .buttonStyle(.plain)
        .disabled(isChecking)
        .opacity(isChecking ? 0.55 : 1)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .pointerStyle(.default)
        .help(Text(verbatim: Chrome.localized(isChecking ? "Checking…" : "Check for updates")))
        .accessibilityLabel(Text(verbatim: Chrome.localized(isChecking ? "Checking…" : "Check for updates")))
        .background { NoWindowDragArea() }
    }
}

private struct UpdateChannelSegmentControl: View {
    @Binding var selection: UpdateChannel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.solidSurfaces) private var solid
    @Namespace private var segmentNamespace

    private var activeFill: Color {
        if let solid { return solid.elevated }
        return colorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.92)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(UpdateChannel.allCases, id: \.self) { channel in
                let isSelected = selection == channel
                Button {
                    guard selection != channel else { return }
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        selection = channel
                    }
                } label: {
                    Text(verbatim: Chrome.localized(channel.title))
                        .font(.ui(.subheadline, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(activeFill)
                                    .shadow(
                                        color: colorScheme == .dark || solid != nil ? .clear : Color.black.opacity(0.08),
                                        radius: 2,
                                        x: 0,
                                        y: 1
                                    )
                                    .overlay {
                                        if let solid {
                                            Capsule(style: .continuous)
                                                .strokeBorder(solid.hairline, lineWidth: 0.5)
                                        }
                                    }
                                    .matchedGeometryEffect(id: "updateChannelActiveSegment", in: segmentNamespace)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
            }
        }
        .padding(2.5)
        .background {
            Capsule(style: .continuous)
                .fill(Chrome.overlay(0.06))
        }
        .pointerStyle(.default)
        .background { NoWindowDragArea() }
    }
}

private struct CircleGoTextLink: View {
    let title: String
    let destination: URL
    let help: String

    @Environment(\.openURL) private var openURL
    @State private var isHovering = false

    var body: some View {
        Button {
            openURL(destination)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: Chrome.localized(title))
                    .font(.ui(.subheadline, weight: .medium))
                    .foregroundStyle(Chrome.primaryText.opacity(isHovering ? 0.94 : 0.72))
                Image("HushwoodCircleGo")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(Chrome.primaryText.opacity(isHovering ? 0.78 : 0.46))
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
            .animation(Chrome.hover, value: isHovering)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .help(Text(verbatim: Chrome.localized(help)))
    }
}
