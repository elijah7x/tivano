import AppKit
import Foundation
import UserNotifications

/// A release version with SemVer prerelease ordering.
struct AppVersion: Comparable, Hashable, CustomStringConvertible, Sendable {
    enum Channel: String, CaseIterable, Codable, Hashable, Sendable {
        case stable
        case preview
        case beta

        static let defaultsKey = "updateChannel"

        static func resolved(from rawValue: String?) -> Channel {
            rawValue.flatMap(Channel.init(rawValue:)) ?? .stable
        }

        func includes(_ releaseChannel: Channel) -> Bool {
            switch self {
            case .stable:
                releaseChannel == .stable
            case .preview:
                releaseChannel == .stable || releaseChannel == .preview
            case .beta:
                true
            }
        }
    }

    let components: [Int]
    let prerelease: [String]
    var isPrerelease: Bool { !prerelease.isEmpty }

    var channel: Channel? {
        guard let first = prerelease.first else { return .stable }
        switch first.lowercased() {
        case "preview":
            return .preview
        case "beta":
            return .beta
        default:
            return nil
        }
    }

    init?(_ raw: String) {
        var text = raw.trimmed
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let sections = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let identifiers = sections.count == 2
            ? sections[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init) : []
        guard identifiers.allSatisfy({ identifier in
            !identifier.isEmpty && identifier.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            } && !(identifier.utf8.allSatisfy { (48...57).contains($0) }
                   && identifier.count > 1 && identifier.hasPrefix("0"))
        }) else { return nil }
        let parts = sections[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let number = Int(part) else { return nil }
            numbers.append(number)
        }
        while numbers.count < 3 { numbers.append(0) }
        components = numbers
        prerelease = identifiers
    }

    var description: String {
        components.map(String.init).joined(separator: ".")
            + (isPrerelease ? "-" + prerelease.joined(separator: ".") : "")
    }

    /// The tag without its leading v: the version as the release calls itself.
    static func text(ofTag tag: String) -> String {
        var text = tag.trimmed
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        return text
    }

    static func releaseChannel(for version: AppVersion, isGitHubPrerelease: Bool) -> Channel? {
        guard let channel = version.channel else { return nil }
        if channel == .stable && isGitHubPrerelease { return nil }
        return channel
    }

    func isEligibleUpdate(over current: AppVersion, channel: Channel) -> Bool {
        self > current && (self.channel.map(channel.includes) ?? false)
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.components != rhs.components {
            return lhs.components.lexicographicallyPrecedes(rhs.components)
        }
        if lhs.isPrerelease != rhs.isPrerelease { return lhs.isPrerelease }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            if left == right { continue }
            let leftNumeric = left.utf8.allSatisfy { (48...57).contains($0) }
            let rightNumeric = right.utf8.allSatisfy { (48...57).contains($0) }
            if leftNumeric != rightNumeric { return leftNumeric }
            // Numeric identifiers can exceed Int's range.
            if leftNumeric, left.count != right.count { return left.count < right.count }
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

typealias UpdateChannel = AppVersion.Channel

/// A newer release on GitHub: what the About page describes and the installer downloads.
struct AvailableUpdate: Codable, Equatable, Sendable {
    var version: String
    var tag: String
    var downloadURL: URL
    var size: Int64?
    /// Present for static feeds; old cached/API results remain decodable without it.
    var sha256: String? = nil
    /// The release description, Markdown as written on GitHub.
    var notes: String
    var releasedAt: Date?
    /// The release page, for reading the notes in the browser.
    var pageURL: URL
    /// True for GitHub prereleases; static feeds and old cached values default to Stable.
    var isPrerelease: Bool = false

    private enum CodingKeys: String, CodingKey {
        case version, tag, downloadURL, size, sha256, notes, releasedAt, pageURL, isPrerelease
    }

    init(
        version: String,
        tag: String,
        downloadURL: URL,
        size: Int64?,
        sha256: String? = nil,
        notes: String,
        releasedAt: Date?,
        pageURL: URL,
        isPrerelease: Bool = false
    ) {
        self.version = version
        self.tag = tag
        self.downloadURL = downloadURL
        self.size = size
        self.sha256 = sha256
        self.notes = notes
        self.releasedAt = releasedAt
        self.pageURL = pageURL
        self.isPrerelease = isPrerelease
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        tag = try container.decode(String.self, forKey: .tag)
        downloadURL = try container.decode(URL.self, forKey: .downloadURL)
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        notes = try container.decode(String.self, forKey: .notes)
        releasedAt = try container.decodeIfPresent(Date.self, forKey: .releasedAt)
        pageURL = try container.decode(URL.self, forKey: .pageURL)
        isPrerelease = try container.decodeIfPresent(Bool.self, forKey: .isPrerelease) ?? false
    }

    /// Only exact, checksummed Stable assets can move between the two trusted origins.
    var fallbackDownloadURL: URL? {
        guard !isPrerelease,
              let parsedVersion = AppVersion(version), !parsedVersion.isPrerelease,
              let sha256, sha256.count == 64,
              sha256.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        let mirror = "https://elijah.ac.cn/tivano/releases/\(tag)/Tivano-\(version).dmg"
        let canonical = "https://github.com/elijah7x/tivano/releases/download/\(tag)/Tivano-\(version).dmg"
        if downloadURL.absoluteString == mirror { return URL(string: canonical) }
        if downloadURL.absoluteString == canonical { return URL(string: mirror) }
        return nil
    }
}

/// Checks the app's GitHub releases for a newer version and remembers what it found.
///
/// A check compares public static feeds concurrently within a bounded response window,
/// falling back to the releases API, and keeps the newest observed stable version with a disk
/// image, and compares it with the running build. The result is persisted, so the About page
/// shows a known update the moment it opens, and `updateAvailable` is recomputed from the
/// running version, so an update that was installed stops being one. Checks run on launch,
/// every six hours while the app runs, when it comes back to the front after a long
/// while, and whenever the About page opens or asks.
@MainActor
@Observable
final class UpdateChecker {
    static let shared = UpdateChecker()

    /// The fork's repository on GitHub.
    nonisolated static let projectURL = URL(string: "https://github.com/elijah7x/tivano")!
    private static let apiURL = URL(string: "https://api.github.com/repos/elijah7x/tivano/releases?per_page=50")!
    private static let feedURLs = [
        URL(string: "https://elijah.ac.cn/tivano/updates.json")!,
        URL(string: "https://elijah7x.github.io/tivano/updates.json")!,
        URL(string: "https://raw.githubusercontent.com/elijah7x/tivano/gh-pages/updates.json")!,
    ]

    /// How often the background check runs, and how stale a check may be before the app
    /// coming to the front runs another.
    private static let checkInterval: TimeInterval = 6 * 60 * 60
    private static let launchDelay: TimeInterval = 8

    private enum Keys {
        static let update = "updateChecker_release"
        static let lastChecked = "updateChecker_lastChecked"
        static let notifiedVersion = "updateChecker_notifiedVersion"
    }

    let currentVersion = AppInfo.releaseVersion

    private(set) var channel: UpdateChannel
    private(set) var update: AvailableUpdate?
    private(set) var isChecking = false
    private(set) var lastCheckedAt: Date?
    /// Why the last check found nothing, for the About page after a manual check.
    private(set) var lastError: String?

    private var defaults: UserDefaults { CaptureRun.defaults ?? .standard }

    /// Only a version newer than the running one is an update; anything else the last check
    /// found is kept for the notes but reads as up to date.
    var updateAvailable: Bool {
        guard let update, let latest = AppVersion(update.version), let current = AppVersion(currentVersion) else { return false }
        return latest.isEligibleUpdate(over: current, channel: channel)
    }

    @ObservationIgnored private var backgroundTask: Task<Void, Never>?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var previewVersion: String?
    @ObservationIgnored private var checkGeneration: UInt64 = 0
    @ObservationIgnored private var activeCheckTask: Task<Bool, Never>?
    @ObservationIgnored private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["User-Agent": "Tivano/\(AppInfo.version)", "Accept": "application/json"]
        return URLSession(configuration: configuration)
    }()

    private init() {
        let defaults = CaptureRun.defaults ?? .standard
        let savedChannel = UpdateChannel.resolved(from: defaults.string(forKey: UpdateChannel.defaultsKey))
        channel = savedChannel
        if let data = defaults.data(forKey: Keys.update),
           let saved = try? JSONDecoder().decode(AvailableUpdate.self, from: data),
           AppVersion(saved.version)?.channel.map(savedChannel.includes) == true {
            update = saved
        }
        lastCheckedAt = defaults.object(forKey: Keys.lastChecked) as? Date
        #if DEBUG
        // `--preview-update 9.9.9` shows the update story without a newer release: the latest
        // real release is offered under that version. Pressing Update & restart then installs
        // that release for real, which only passes verification when its version is the one shown.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--preview-update"), index + 1 < arguments.count {
            previewVersion = arguments[index + 1]
        }
        #endif
    }

    // MARK: - Schedule

    /// The launch check, the six-hourly one after it, and a catch-up when the app comes to
    /// the front after a long sleep.
    func startBackgroundChecks() {
        guard backgroundTask == nil, !CaptureRun.isEnabled, AppInfo.allowsAppUpdates else { return }
        backgroundTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.launchDelay))
            while !Task.isCancelled {
                await self?.check(background: true)
                try? await Task.sleep(for: .seconds(Self.checkInterval))
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stale = lastCheckedAt.map { Date.now.timeIntervalSince($0) > Self.checkInterval } ?? true
                if stale { await check(background: true) }
            }
        }
    }

    // MARK: - Checking

    func channelChanged(to newChannel: UpdateChannel) {
        guard newChannel != channel else { return }
        channel = newChannel
        activeCheckTask?.cancel()
        checkGeneration &+= 1
        isChecking = false
        activeCheckTask = nil
        update = nil
        lastError = nil
        lastCheckedAt = nil
        let defaults = self.defaults
        defaults.removeObject(forKey: Keys.update)
        defaults.removeObject(forKey: Keys.lastChecked)
        AppUpdater.shared.updateChannelChanged(to: newChannel)
        if AppInfo.allowsAppUpdates && !CaptureRun.isEnabled {
            Task { [weak self] in
                await self?.check(force: true)
            }
        }
    }

    /// Reads the releases and updates the state. Returns whether an update is available
    /// afterwards. A background check also posts the one notification a new version gets.
    @discardableResult
    func check(background: Bool = false, force: Bool = false) async -> Bool {
        guard AppInfo.allowsAppUpdates else { return false }
        if !force && isChecking { return updateAvailable }
        if force {
            activeCheckTask?.cancel()
        }
        checkGeneration &+= 1
        let generation = checkGeneration
        let targetChannel = channel
        let savedUpdate = update
        isChecking = true
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.checkGeneration == generation {
                    self.isChecking = false
                    self.activeCheckTask = nil
                }
            }
            do {
                var found = try await self.fetchUpdate(channel: targetChannel, saved: savedUpdate)
                if let previewVersion = self.previewVersion {
                    found.version = previewVersion
                }
                if found.size == nil {
                    found.size = await self.downloadSize(of: found.downloadURL)
                }
                try Task.checkCancellation()
                guard self.checkGeneration == generation && self.channel == targetChannel && !Task.isCancelled else {
                    return self.updateAvailable
                }
                self.update = found
                self.lastError = nil
                self.lastCheckedAt = .now
                self.persist()
                if self.updateAvailable, !CaptureRun.isEnabled { AppUpdater.shared.prepareInBackground(found) }
                if background, self.updateAvailable {
                    self.notifyOnce(about: found)
                }
            } catch is CancellationError {
                return self.updateAvailable
            } catch {
                guard self.checkGeneration == generation && self.channel == targetChannel && !Task.isCancelled else {
                    return self.updateAvailable
                }
                self.lastError = (error as? UpdateError)?.errorDescription ?? Chrome.localized("Couldn't reach any update source.")
                self.lastCheckedAt = .now
                self.defaults.set(self.lastCheckedAt, forKey: Keys.lastChecked)
            }
            return self.updateAvailable
        }
        activeCheckTask = task
        return await task.value
    }

    private func fetchUpdate(channel: UpdateChannel, saved: AvailableUpdate?) async throws -> AvailableUpdate {
        // A whole-resource deadline also bounds slow trickles, not only idle waits.
        // Verified in the SDK NSURLSession.h timeoutIntervalForResource contract.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 2
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["User-Agent": "Tivano/\(AppInfo.version)", "Accept": "application/json"]
        let feedSession = URLSession(configuration: configuration)
        defer { feedSession.invalidateAndCancel() }
        let candidates = await withTaskGroup(of: AvailableUpdate?.self, returning: [AvailableUpdate].self) { group in
            for url in Self.feedURLs {
                group.addTask {
                    do {
                        let (data, response) = try await feedSession.data(from: url)
                        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
                        return try Self.updateFromFeed(data, channel: channel)
                    } catch {
                        return nil
                    }
                }
            }
            var results: [AvailableUpdate] = []
            for await result in group {
                if let result { results.append(result) }
            }
            return results
        }
        try Task.checkCancellation()
        let best = try Self.selectBestFeedCandidate(from: candidates)
        if let found = best {
            let olderThanSaved = saved.flatMap { AppVersion($0.version) }
                .map { $0 > AppVersion(found.version)! } ?? false
            if !olderThanSaved && channel == .stable {
                return try Self.reconcile(found, with: saved)
            }
        }
        let releases: [GitHubRelease]
        do {
            releases = try await fetchReleases()
        } catch {
            try Task.checkCancellation()
            if let best, Self.canFallbackToFeed(best, current: currentVersion, saved: saved, channel: channel) {
                return try Self.reconcile(best, with: saved)
            }
            throw error
        }
        try Task.checkCancellation()
        let apiCandidate = Self.newestRelease(in: releases, channel: channel)
        guard let found = Self.pickPreferredUpdate(feed: best, api: apiCandidate) else {
            throw UpdateError.noRelease
        }
        return try Self.reconcile(found, with: saved)
    }

    nonisolated static func selectBestFeedCandidate(from candidates: [AvailableUpdate]) throws -> AvailableUpdate? {
        let valid = candidates.compactMap { candidate in
            AppVersion(candidate.version).map { (candidate, $0) }
        }
        guard let maxVersion = valid.map(\.1).max() else { return nil }
        let peers = valid.filter { $0.1 == maxVersion }.map(\.0)
        guard let first = peers.first, peers.allSatisfy({ $0.sha256 == first.sha256 && $0.size == first.size }) else {
            throw UpdateError.invalidFeed
        }
        return peers.first(where: { $0.downloadURL.host?.lowercased() == "github.com" }) ?? first
    }

    nonisolated static func reconcile(_ found: AvailableUpdate, with saved: AvailableUpdate?) throws -> AvailableUpdate {
        guard let saved, let old = AppVersion(saved.version), let new = AppVersion(found.version) else { return found }
        guard new >= old else { throw UpdateError.noRelease }
        if new == old, let knownDigest = saved.sha256 {
            if let digest = found.sha256 {
                guard digest == knownDigest, saved.size == nil || saved.size == found.size else {
                    throw UpdateError.invalidFeed
                }
            } else {
                // API fallback must not erase the integrity metadata of a known release.
                return saved
            }
        }
        return found
    }

    nonisolated static func updateFromFeed(_ data: Data, channel: UpdateChannel = .stable, now: Date = .now) throws -> AvailableUpdate {
        guard data.count <= 1_048_576 else { throw UpdateError.invalidFeed }
        let feed = try JSONDecoder().decode(StaticUpdateFeed.self, from: data)
        guard feed.schemaVersion == 1, let found = newestRelease(in: feed.releases, channel: channel, now: now),
              found.releasedAt != nil, let digest = found.sha256, digest.count == 64,
              digest.allSatisfy({ "0123456789abcdef".contains($0) }),
              let size = found.size, size > 0 else { throw UpdateError.invalidFeed }
        let expected = "https://github.com/elijah7x/tivano/releases/download/\(found.tag)/Tivano-\(found.version).dmg"
        let mirror = "https://elijah.ac.cn/tivano/releases/\(found.tag)/Tivano-\(found.version).dmg"
        guard [expected, mirror].contains(found.downloadURL.absoluteString) else { throw UpdateError.invalidFeed }
        return found
    }

    nonisolated static func pickPreferredUpdate(feed: AvailableUpdate?, api: AvailableUpdate?) -> AvailableUpdate? {
        switch (feed, api) {
        case (nil, nil):
            return nil
        case (let feed?, nil):
            return feed
        case (nil, let api?):
            return api
        case (let feed?, let api?):
            guard let feedVersion = AppVersion(feed.version) else { return api }
            guard let apiVersion = AppVersion(api.version) else { return feed }
            return apiVersion > feedVersion ? api : feed
        }
    }

    nonisolated static func canFallbackToFeed(
        _ feed: AvailableUpdate?,
        current currentVersion: String,
        saved: AvailableUpdate?,
        channel: UpdateChannel
    ) -> Bool {
        guard let feed, let feedVersion = AppVersion(feed.version) else { return false }
        if let saved, let savedVersion = AppVersion(saved.version), savedVersion > feedVersion {
            return false
        }
        if channel == .stable { return true }
        return AppVersion(currentVersion).map { feedVersion.isEligibleUpdate(over: $0, channel: channel) } ?? false
    }

    private func fetchReleases() async throws -> [GitHubRelease] {
        try Task.checkCancellation()
        var token = GitHubCredentials.storedToken()
        if token == nil, !defaults.bool(forKey: "GitHubCLIDeclined") {
            await LoginEnvironment.load()
            token = await GitHubCredentials.cliToken()
        }
        try Task.checkCancellation()
        do {
            return try await fetchReleases(token: token)
        } catch UpdateError.unauthorized where token != nil {
            // An expired login must not prevent checking this public repository.
            return try await fetchReleases(token: nil)
        }
    }

    private func fetchReleases(token: String?) async throws -> [GitHubRelease] {
        var request = URLRequest(url: Self.apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request, delegate: GitHubUpdateRequestDelegate())
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse(-1) }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateError.httpFailure(data: data, response: http, authenticated: token != nil)
        }
        return try JSONDecoder().decode([GitHubRelease].self, from: data)
    }

    /// The newest eligible release that ships a disk image.
    nonisolated static func newestRelease(in releases: [GitHubRelease], channel: UpdateChannel = .stable, now: Date = .now) -> AvailableUpdate? {
        var best: (AppVersion, AvailableUpdate)?
        for release in releases {
            guard !release.isDraft,
                  let version = AppVersion(release.tagName),
                  let releaseChannel = AppVersion.releaseChannel(for: version, isGitHubPrerelease: release.isPrerelease),
                  channel.includes(releaseChannel) else { continue }
            if let releasedAt = release.releasedAt, releasedAt > now { continue }
            guard let asset = release.assets.first(where: { $0.isDiskImage }) else { continue }
            guard let downloadURL = URL(string: asset.browserDownloadURL) else { continue }
            let candidate = AvailableUpdate(
                version: AppVersion.text(ofTag: release.tagName),
                tag: release.tagName,
                downloadURL: downloadURL,
                size: asset.size,
                sha256: asset.sha256,
                notes: release.body ?? "",
                releasedAt: release.releasedAt,
                pageURL: projectURL.appending(path: "releases/tag/\(release.tagName)"),
                isPrerelease: release.isPrerelease
            )
            if let current = best, current.0 >= version { continue }
            best = (version, candidate)
        }
        return best?.1
    }

    /// The image's size from a HEAD request, for the About page. Nothing depends on it.
    private func downloadSize(of url: URL) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }

    private func persist() {
        let defaults = self.defaults
        if let update, let data = try? JSONEncoder().encode(update) {
            defaults.set(data, forKey: Keys.update)
        } else {
            defaults.removeObject(forKey: Keys.update)
        }
        defaults.set(lastCheckedAt, forKey: Keys.lastChecked)
    }

    // MARK: - Notification

    /// One banner per version, the first time a background check finds it. Tapping it opens
    /// Settings on About, where the update installs.
    private func notifyOnce(about update: AvailableUpdate) {
        let defaults = self.defaults
        guard defaults.string(forKey: Keys.notifiedVersion) != update.version else { return }
        defaults.set(update.version, forKey: Keys.notifiedVersion)
        let content = UNMutableNotificationContent()
        content.title = String(format: Chrome.localized("Tivano %@ is available"), update.version)
        content.body = Chrome.localized("Open Settings › Version to update and restart.")
        content.userInfo = ["update": update.version]
        let request = UNNotificationRequest(identifier: "update-\(update.version)", content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            }
            try? await center.add(request)
        }
    }
}

/// Release metadata stays on the API host; a redirect must not carry a token to a download host.
private final class GitHubUpdateRequestDelegate: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard request.url?.scheme == "https", request.url?.host == "api.github.com",
              request.url?.port == nil || request.url?.port == 443 else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private struct StaticUpdateFeed: Decodable {
    var schemaVersion: Int
    var releases: [GitHubRelease]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case releases
    }
}

enum UpdateError: LocalizedError {
    case invalidFeed
    case noRelease
    case badResponse(Int)
    case unauthorized
    case rateLimited(until: Date?, authenticated: Bool)

    static func httpFailure(data: Data, response: HTTPURLResponse, authenticated: Bool) -> UpdateError {
        if response.statusCode == 401 { return .unauthorized }
        if response.statusCode == 403 || response.statusCode == 429 {
            let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
            let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
            if response.statusCode == 429 || remaining == "0" || retryAfter != nil
                || message?.localizedCaseInsensitiveContains("rate limit") == true {
                var until: Date?
                if let seconds = retryAfter.flatMap(TimeInterval.init) {
                    until = .now.addingTimeInterval(max(0, seconds))
                } else if remaining == "0",
                          let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init) {
                    until = Date(timeIntervalSince1970: reset)
                }
                return .rateLimited(until: until, authenticated: authenticated)
            }
        }
        return .badResponse(response.statusCode)
    }

    var errorDescription: String? {
        switch self {
        case .invalidFeed: return Chrome.localized("The update information could not be read.")
        case .noRelease: return Chrome.localized("No release with a disk image was found.")
        case .badResponse(let status): return String(format: Chrome.localized("GitHub answered with HTTP %lld."), status)
        case .unauthorized: return Chrome.localized("Your GitHub sign-in expired. Connect again.")
        case .rateLimited(let until, let authenticated):
            if let until {
                let key = authenticated
                    ? "GitHub's request limit was reached. Try again after %@."
                    : "GitHub's anonymous request limit was reached. Try again after %@ or download Tivano from its releases page."
                return String(format: Chrome.localized(key), until.formatted(date: .omitted, time: .shortened))
            }
            return Chrome.localized(authenticated
                ? "GitHub's request limit was reached. Try again later."
                : "GitHub's anonymous request limit was reached. Try again later or download Tivano from its releases page.")
        }
    }
}

/// The parts of a GitHub release the checker reads.
struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        var name: String
        var browserDownloadURL: String
        var size: Int64?
        var sha256: String? = nil

        var isDiskImage: Bool {
            name.lowercased().hasSuffix(".dmg") || browserDownloadURL.lowercased().hasSuffix(".dmg")
        }

        private enum CodingKeys: String, CodingKey {
            case name, size, sha256, digest
            case browserDownloadURL = "browser_download_url"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            browserDownloadURL = try container.decode(String.self, forKey: .browserDownloadURL)
            size = try container.decodeIfPresent(Int64.self, forKey: .size)
            let feedHash = try container.decodeIfPresent(String.self, forKey: .sha256)
            let digest = try container.decodeIfPresent(String.self, forKey: .digest)
            func checkedHash(_ value: String, key: CodingKeys) throws -> String {
                guard value.utf8.count == 64, value.utf8.allSatisfy({
                    (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Invalid SHA-256 checksum")
                }
                return value.lowercased()
            }
            let normalizedFeed = try feedHash.map { try checkedHash($0, key: .sha256) }
            let normalizedDigest: String?
            if let digest {
                guard digest.hasPrefix("sha256:") else {
                    throw DecodingError.dataCorruptedError(forKey: .digest, in: container, debugDescription: "Unsupported asset digest")
                }
                normalizedDigest = try checkedHash(String(digest.dropFirst(7)), key: .digest)
            } else {
                normalizedDigest = nil
            }
            if let normalizedFeed, let normalizedDigest, normalizedFeed != normalizedDigest {
                throw DecodingError.dataCorruptedError(forKey: .digest, in: container, debugDescription: "Conflicting asset checksums")
            }
            sha256 = normalizedFeed ?? normalizedDigest
        }
    }

    var tagName: String
    var name: String?
    var body: String?
    var releasedAt: Date?
    var isDraft: Bool
    var isPrerelease: Bool
    var assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name, body, assets
        case releasedAt = "published_at"
        case draft, prerelease
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try container.decode(String.self, forKey: .tagName)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        body = try container.decodeIfPresent(String.self, forKey: .body)
        releasedAt = try container.decodeIfPresent(String.self, forKey: .releasedAt).flatMap(Self.parseDate)
        isDraft = try container.decodeIfPresent(Bool.self, forKey: .draft) ?? false
        isPrerelease = try container.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
        assets = try container.decodeIfPresent([Asset].self, forKey: .assets) ?? []
    }

    /// GitHub writes `2026-09-13T18:28:42Z`; the fraction is optional.
    nonisolated static func parseDate(_ text: String) -> Date? {
        ISO8601.date(from: text)
    }
}
