import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import Synchronization

/// Where the update story's slider is between its phases. The phase boundaries are the
/// milestones the slider ticks past: download done, verified, handed off, installed.
enum UpdateProgressMilestones {
    /// What the head creeps toward while the connection is being made.
    static let preparingCeiling = 0.05
    static let downloadEnd = 0.55
    static let verifyEnd = 0.70
    /// What the head creeps toward while the image is mounted and the app staged.
    static let stagingCeiling = 0.82
    /// The installer has the update; the app quits.
    static let handoffEnd = 0.86
    /// Crossed by the post-relaunch sweep to 100%.
    static let installDot = 0.96
    static let dots = [downloadEnd, verifyEnd, handoffEnd, installDot]
}

/// The one source of truth for the update story the About page tells: the installer reports
/// real phases and byte progress here, and the version pill renders it as the slider.
///
/// The track only ever moves forward. Phases without byte progress (connecting, staging) creep
/// toward their ceiling so the head never freezes, and never reach the next milestone on their own.
@MainActor
@Observable
final class UpdateInstallProgress {
    static let shared = UpdateInstallProgress()

    /// The raw target, in its own observable so a download's many reports a second re-render
    /// only the slider that chases it, not the page around it.
    @MainActor
    @Observable
    final class FractionTarget {
        fileprivate(set) var value = 0.0
    }

    enum Phase: Equatable {
        case idle
        /// Connecting; no bytes yet.
        case preparing
        case downloading
        /// The image is mounted and the app in it checked.
        case verifying
        /// The verified app is copied next to the installed one.
        case staging
        /// The installer owns the update; the app is about to quit.
        case handoff
        /// After the relaunch: the sweep to 100%.
        case celebrating
        /// Briefly, before the pill returns to its ready face.
        case failed
    }

    private(set) var phase: Phase = .idle
    let fractionTarget = FractionTarget()
    var fraction: Double { fractionTarget.value }

    /// Set at launch when this process is the relaunch after an install; the About page
    /// consumes it and plays the finishing sweep.
    private(set) var hasPendingCelebration = false

    @ObservationIgnored private var creepTask: Task<Void, Never>?
    @ObservationIgnored private var creepCeiling = 0.0
    @ObservationIgnored private var creepRate = 0.0
    @ObservationIgnored private var failureReset: Task<Void, Never>?

    private init() {}

    /// While the pill shows the slider rather than a face.
    var showsProgressUI: Bool {
        switch phase {
        case .idle, .failed: false
        default: true
        }
    }

    var isInstallRunning: Bool {
        switch phase {
        case .preparing, .downloading, .verifying, .staging, .handoff: true
        default: false
        }
    }

    // MARK: - Reported by the installer

    func begin() {
        cancelFailureReset()
        phase = .preparing
        fractionTarget.value = 0.004
        Haptics.perform(.generic)
        startCreep(toward: UpdateProgressMilestones.preparingCeiling, rate: 0.05)
    }

    /// Byte progress in 0...1. Zero or less means the size is unknown; the head then creeps
    /// toward mid-download so it keeps visibly moving.
    func noteDownloadProgress(_ downloadFraction: Double) {
        if phase == .preparing {
            phase = .downloading
        } else if phase != .downloading {
            return
        }
        guard downloadFraction > 0 else {
            startCreep(toward: 0.50, rate: 0.012)
            return
        }
        stopCreep()
        let start = UpdateProgressMilestones.preparingCeiling
        let end = UpdateProgressMilestones.downloadEnd
        apply(start + (end - start) * min(downloadFraction, 1))
    }

    func beginVerification() {
        guard isInstallRunning else { return }
        stopCreep()
        phase = .verifying
        apply(UpdateProgressMilestones.downloadEnd)
        startCreep(toward: UpdateProgressMilestones.verifyEnd - 0.02, rate: 0.12)
    }

    func beginStaging() {
        guard isInstallRunning else { return }
        stopCreep()
        phase = .staging
        apply(UpdateProgressMilestones.verifyEnd)
        startCreep(toward: UpdateProgressMilestones.stagingCeiling, rate: 0.10)
    }

    func noteHandoff() {
        guard isInstallRunning else { return }
        stopCreep()
        phase = .handoff
        apply(UpdateProgressMilestones.handoffEnd)
    }

    /// A step failed. The pill goes back to its ready face; the installer explains why.
    func fail() {
        guard isInstallRunning else { return }
        stopCreep()
        phase = .failed
        Haptics.perform(.levelChange)
        failureReset = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, phase == .failed else { return }
            resetToIdle()
        }
    }

    // MARK: - After the relaunch

    func armCelebration() {
        hasPendingCelebration = true
    }

    /// Mounts the slider at the handoff position; the page then sweeps it home.
    func consumePendingCelebration() -> Bool {
        guard hasPendingCelebration else { return false }
        hasPendingCelebration = false
        stopCreep()
        cancelFailureReset()
        phase = .celebrating
        fractionTarget.value = UpdateProgressMilestones.handoffEnd
        return true
    }

    func finishCelebrationSweep() {
        guard phase == .celebrating else { return }
        apply(1, firesHaptics: false)
    }

    func completeCelebration() {
        guard phase == .celebrating else { return }
        resetToIdle()
    }

    // MARK: - Internals

    private func resetToIdle() {
        stopCreep()
        cancelFailureReset()
        phase = .idle
        fractionTarget.value = 0
    }

    private func cancelFailureReset() {
        failureReset?.cancel()
        failureReset = nil
    }

    /// Moves the head forward, never back, and ticks once per milestone crossed.
    private func apply(_ newValue: Double, firesHaptics: Bool = true) {
        let clamped = min(max(newValue, 0), 1)
        guard clamped > fraction else { return }
        let previous = fraction
        fractionTarget.value = clamped
        guard firesHaptics else { return }
        for dot in UpdateProgressMilestones.dots where previous < dot && clamped >= dot {
            Haptics.perform(dot == UpdateProgressMilestones.handoffEnd ? .levelChange : .alignment)
        }
    }

    private func startCreep(toward ceiling: Double, rate: Double) {
        creepCeiling = ceiling
        creepRate = rate
        guard creepTask == nil else { return }
        creepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(125))
                guard let self, !Task.isCancelled else { return }
                let remaining = creepCeiling - fraction
                guard remaining > 0.0005 else {
                    creepTask = nil
                    return
                }
                apply(fraction + remaining * creepRate)
            }
        }
    }

    private func stopCreep() {
        creepTask?.cancel()
        creepTask = nil
    }
}

/// Downloads a release, checks it is this app's, and hands it to a small installer that swaps
/// it in once the app has quit and relaunches it.
///
/// The image is mounted and its app copied out; the copy is what gets checked (its Developer
/// ID signature must be the team's and its identifier this app's, its version the one the
/// user accepted, and Gatekeeper must accept it) and what gets installed. The running app
/// cannot replace itself, so a shell script waits for it to quit, moves the old bundle aside,
/// moves the new one into its place, clears the quarantine the check already covered, and
/// opens it. A marker in the defaults lets the relaunched build finish the story.
enum AutoUpdateState: Equatable {
    case idle
    case downloading(version: String)
    case ready(version: String)
    case failed(version: String, reason: AutoUpdateFailure)
}

enum AutoUpdateFailure: Equatable { case download, verification, install }

@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    nonisolated static let teamID = "5WF7HRPLRX"
    private static let relaunchVersionKey = "appUpdater_pendingRelaunchVersion"
    /// How long the app may stay alive after the handoff before the installer is called off.
    private static let handoffTimeout: TimeInterval = 25

    private var installTask: Task<Void, Never>?
    @ObservationIgnored private var installingVersion: String?
    private var progress: UpdateInstallProgress { .shared }

    private(set) var autoUpdate: AutoUpdateState = .idle {
        didSet { scheduleIdleInstall() }
    }
    @ObservationIgnored private var idleTimer: DispatchSourceTimer?
    private static let silentKey = "appUpdater_silentRelaunch"
    private static let threadKey = "appUpdater_selectedThread"
    private static let visibleKey = "appUpdater_mainVisible"
    private(set) var silentRelaunch = false
    private(set) var restoredThreadID: UUID?
    private(set) var restoreMainWindow = false
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var powerOffObserver: NSObjectProtocol?
    /// Logout, restart or shutdown can kill the installer mid-swap; the update waits for an ordinary quit.
    @ObservationIgnored private var isPoweringOff = false
    private var handedOff = false
    @ObservationIgnored private var isClearingStorage = false
    @ObservationIgnored private var deferredPreparation: AvailableUpdate?
    /// A silent install quits without any alert; a failed save cancels it quietly instead.
    private(set) var isSilentHandoff = false
    private var automaticEnabled: Bool {
        UserDefaults.standard.object(forKey: "autoUpdateEnabled") as? Bool ?? true
    }
    private var updateChannel: UpdateChannel {
        UpdateChannel.resolved(from: UserDefaults.standard.string(forKey: UpdateChannel.defaultsKey))
    }
    private var updatesRoot: URL { StoragePaths.root.appending(path: "Updates") }
    private func stagedApp(_ version: String) -> URL {
        updatesRoot.appending(path: version).appending(path: Bundle.main.bundleURL.lastPathComponent)
    }

    private init() {
        guard AppInfo.allowsAppUpdates, !CaptureRun.isEnabled else { return }
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppUpdater.shared.isPoweringOff = true }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await clearObsoleteStorage()
            } catch {
                NSLog("Update storage cleanup was deferred: %@", error.localizedDescription)
            }
        }
    }

    private var storageIsInUse: Bool {
        if prepareTask != nil || installTask != nil || handedOff || isSilentHandoff || isPoweringOff
            || progress.isInstallRunning { return true }
        switch autoUpdate {
        case .downloading, .ready: return true
        case .idle, .failed: return false
        }
    }

    func measureStorage() async throws -> RuntimeStorageUsage {
        guard AppInfo.allowsAppUpdates, !CaptureRun.isEnabled else { return RuntimeStorageUsage() }
        let root = updatesRoot
        let appName = Bundle.main.bundleURL.lastPathComponent
        let version = AppInfo.version
        let wasInUse = storageIsInUse || isClearingStorage
        var usage = try await Task.detached(priority: .utility) {
            let scan = try Self.storageFolders(root: root, appName: appName, currentVersion: version)
            guard scan.failures.isEmpty else { throw StorageErrors(failures: scan.failures) }
            var result = RuntimeStorageUsage()
            for folder in scan.folders {
                result.totalBytes = try Self.addStorageBytes(result.totalBytes, folder.bytes, at: folder.url)
                if folder.isObsolete && !folder.hasInstallerFiles {
                    result.cleanableBytes = try Self.addStorageBytes(result.cleanableBytes, folder.bytes, at: folder.url)
                }
            }
            for job in scan.cleanupJobs {
                let bytes = try Self.cleanupBytes(job)
                result.totalBytes = try Self.addStorageBytes(result.totalBytes, bytes, at: job)
                result.cleanableBytes = try Self.addStorageBytes(result.cleanableBytes, bytes, at: job)
            }
            return result
        }.value
        if wasInUse || storageIsInUse || isClearingStorage { usage.cleanableBytes = 0 }
        return usage
    }

    func clearObsoleteStorage() async throws {
        guard AppInfo.allowsAppUpdates, !CaptureRun.isEnabled else { return }
        guard !storageIsInUse, !isClearingStorage else {
            throw CocoaError(.fileLocking, userInfo: [NSFilePathErrorKey: updatesRoot.path])
        }
        // Hold this across the detached work: no prepare, install or handoff may start at an await.
        isClearingStorage = true
        idleTimer?.cancel()
        idleTimer = nil
        defer {
            isClearingStorage = false
            let pending = deferredPreparation
            deferredPreparation = nil
            scheduleIdleInstall()
            if let pending { prepareInBackground(pending) }
        }
        let root = updatesRoot
        let appName = Bundle.main.bundleURL.lastPathComponent
        let version = AppInfo.version
        try await Task.detached(priority: .utility) {
            let scan = try Self.storageFolders(root: root, appName: appName, currentVersion: version)
            var failures = scan.failures
            for job in scan.cleanupJobs {
                do { try Self.resumeCleanup(job) }
                catch { failures.append(error as NSError) }
            }
            for folder in scan.folders where folder.isObsolete && !folder.hasInstallerFiles {
                do { try Self.removeStorageFolder(folder, appName: appName) }
                catch { failures.append(error as NSError) }
            }
            if !failures.isEmpty { throw StorageErrors(failures: failures) }
        }.value
    }

    private struct StorageFolder: Sendable {
        let url: URL
        let bytes: Int64
        let isObsolete: Bool
        let hasInstallerFiles: Bool
        let parentIdentity: StorageIdentity
        let identities: [String: StorageIdentity]
    }

    private struct StorageScan: Sendable {
        var folders: [StorageFolder] = []
        var failures: [NSError] = []
        var cleanupJobs: [URL] = []
    }

    private struct StorageErrors: LocalizedError {
        let failures: [NSError]
        var errorDescription: String? {
            failures.map { error in
                [error.userInfo[NSFilePathErrorKey] as? String, error.localizedDescription]
                    .compactMap { $0 }.joined(separator: ": ")
            }.joined(separator: "\n")
        }
    }

    nonisolated private static func storageFolders(root: URL, appName: String, currentVersion: String) throws -> StorageScan {
        do {
            try validateStorageDirectory(root)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else { throw error }
            return StorageScan()
        }
        var ancestor = root.deletingLastPathComponent()
        while ancestor.path != "/" {
            try validateStorageDirectory(ancestor)
            ancestor.deleteLastPathComponent()
        }
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var scan = StorageScan()
        for folder in folders {
            if cleanupID(folder.lastPathComponent) != nil {
                scan.cleanupJobs.append(folder)
                continue
            }
            guard storageVersion(folder.lastPathComponent) != nil else { continue }
            do {
                scan.folders.append(try storageFolder(folder, appName: appName, currentVersion: currentVersion))
            } catch {
                scan.failures.append(error as NSError)
            }
        }
        return scan
    }

    nonisolated private static func storageVersion(_ text: String) -> AppVersion? {
        guard text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              text.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45 }) else { return nil }
        return AppVersion(text)
    }

    nonisolated private static func storageFolder(_ folder: URL, appName: String, currentVersion: String) throws -> StorageFolder {
        guard let version = storageVersion(folder.lastPathComponent), let current = AppVersion(currentVersion) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: folder.path])
        }
        try validateStorageDirectory(folder)
        let parent = try openStorageDirectory(folder.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let descriptor = try openStorageDirectory(folder)
        defer { Darwin.close(descriptor) }
        let parentIdentity = try storageIdentity(parent)
        let identities = try storageSnapshot(descriptor)
        let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let names = Set(children.map(\.lastPathComponent))
        guard !names.isEmpty, names.isSubset(of: [appName, "install.sh", "install.log", "install.complete"]) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: folder.path])
        }
        let app = folder.appendingPathComponent(appName, isDirectory: true)
        var bytes: Int64 = 0
        for child in children {
            bytes = try addStorageBytes(bytes, storageBytes(at: child, appRoot: app), at: folder)
        }
        let hasMarkers = !names.subtracting([appName]).isEmpty
        // Old installers have no completion evidence. Protect only their own directory.
        let completed = try names.contains("install.complete") && names.contains("install.sh")
            && String(contentsOf: folder.appendingPathComponent("install.complete"), encoding: .utf8) == "complete\n"
            && String(contentsOf: folder.appendingPathComponent("install.sh"), encoding: .utf8) == installerScript
        if names.contains(appName) {
            try validateStorageDirectory(app)
            try verifySignature(of: app)
            guard let installed = Bundle(url: app).flatMap({ AppInfo.releaseVersion(in: $0) }),
                  AppVersion(installed) == version else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: app.path])
            }
        } else if !hasMarkers {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: folder.path])
        }
        guard try storageSnapshot(descriptor) == identities,
              try storageIdentity(at: folder.lastPathComponent, parent: parent) == identities[""],
              try storageIdentityAtPath(folder.deletingLastPathComponent()) == parentIdentity else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: folder.path])
        }
        return StorageFolder(url: folder, bytes: bytes, isObsolete: version <= current,
                             hasInstallerFiles: hasMarkers && !completed,
                             parentIdentity: parentIdentity, identities: identities)
    }

    nonisolated private static func validateStorageDirectory(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isVolumeKey])
        guard values.isDirectory == true, values.isSymbolicLink == false, values.isVolume == false,
              url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    nonisolated private static func storageBytes(at url: URL, appRoot: URL) throws -> Int64 {
        guard !url.lastPathComponent.hasSuffix(".previous") else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        // attributesOfItem reports the link itself; resourceValues and resolvingSymlinks may follow it.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let type = attributes[.type] as? FileAttributeType
        if type == .typeSymbolicLink {
            guard url.path.hasPrefix(appRoot.path + "/") else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
            }
            return 0
        }
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        if type == .typeDirectory {
            try validateStorageDirectory(url)
            var bytes: Int64 = 0
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                bytes = try addStorageBytes(bytes, storageBytes(at: child, appRoot: appRoot), at: url)
            }
            return bytes
        }
        guard type == .typeRegular,
              let references = attributes[.referenceCount] as? NSNumber, references.uint64Value == 1,
              let size = attributes[.size] as? NSNumber, size.int64Value >= 0 else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        return size.int64Value
    }

    private struct StorageIdentity: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let type: UInt16
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            type = info.st_mode & mode_t(S_IFMT)
            // Directory size/times change as children are removed during a retry.
            let directory = type == mode_t(S_IFDIR)
            size = directory ? 0 : info.st_size
            modifiedSeconds = directory ? 0 : Int64(info.st_mtimespec.tv_sec)
            modifiedNanos = directory ? 0 : Int64(info.st_mtimespec.tv_nsec)
        }
    }

    private struct CleanupManifest: Codable {
        let format: Int
        let version: String
        let appName: String
        let directory: StorageIdentity
        let identities: [String: StorageIdentity]
    }

    nonisolated private static func openStorageDirectory(_ url: URL) throws -> Int32 {
        var descriptor = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw storagePOSIXError(url) }
        do {
            for component in url.standardizedFileURL.pathComponents.dropFirst() {
                let next = Darwin.openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw storagePOSIXError(url) }
                Darwin.close(descriptor)
                descriptor = next
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    nonisolated private static func storageIdentity(_ descriptor: Int32) throws -> StorageIdentity {
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return StorageIdentity(info)
    }

    nonisolated private static func storageIdentity(at name: String, parent: Int32) throws -> StorageIdentity {
        var info = stat()
        guard Darwin.fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return StorageIdentity(info)
    }

    nonisolated private static func storageIdentityAtPath(_ url: URL) throws -> StorageIdentity {
        let descriptor = try openStorageDirectory(url)
        defer { Darwin.close(descriptor) }
        return try storageIdentity(descriptor)
    }

    nonisolated private static func storageSnapshot(_ descriptor: Int32) throws -> [String: StorageIdentity] {
        let root = try storageIdentity(descriptor)
        var result = ["": root]
        for name in try storageChildNames(descriptor, at: URL(fileURLWithPath: "/")) {
            var info = stat()
            guard Darwin.fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let identity = StorageIdentity(info)
            guard identity.device == root.device, !name.hasSuffix(".previous") else { throw CocoaError(.fileReadCorruptFile) }
            if identity.type == mode_t(S_IFDIR) {
                let child = Darwin.openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                defer { Darwin.close(child) }
                guard try storageIdentity(child) == identity else { throw CocoaError(.fileReadUnknown) }
                for (path, value) in try storageSnapshot(child) {
                    result[path.isEmpty ? name : name + "/" + path] = value
                }
            } else {
                guard (identity.type == mode_t(S_IFREG) && info.st_nlink == 1)
                        || identity.type == mode_t(S_IFLNK) else { throw CocoaError(.fileReadCorruptFile) }
                result[name] = identity
            }
        }
        return result
    }

    nonisolated private static func cleanupID(_ name: String) -> UUID? {
        guard name.hasPrefix(".cleanup-") else { return nil }
        return UUID(uuidString: String(name.dropFirst(".cleanup-".count)))
    }

    nonisolated private static func quarantineStorageFolder(_ folder: StorageFolder, appName: String) throws -> URL {
        guard folder.isObsolete, !folder.hasInstallerFiles else { throw CocoaError(.fileLocking) }
        let parent = try openStorageDirectory(folder.url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let source = Darwin.openat(parent, folder.url.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw storagePOSIXError(folder.url) }
        defer { Darwin.close(source) }
        guard try storageIdentity(parent) == folder.parentIdentity,
              try storageSnapshot(source) == folder.identities else { throw CocoaError(.fileWriteUnknown) }
        let job = folder.url.deletingLastPathComponent().appendingPathComponent(".cleanup-" + UUID().uuidString)
        guard Darwin.mkdirat(parent, job.lastPathComponent, mode_t(0o700)) == 0 else { throw storagePOSIXError(job) }
        let descriptor = Darwin.openat(parent, job.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw storagePOSIXError(job) }
        defer { Darwin.close(descriptor) }
        let manifest = CleanupManifest(format: 1, version: folder.url.lastPathComponent, appName: appName,
                                       directory: try storageIdentity(descriptor), identities: folder.identities)
        let data = try JSONEncoder().encode(manifest)
        guard data.count <= 16 * 1_024 * 1_024 else { throw CocoaError(.fileWriteOutOfSpace) }
        try publishCleanupManifest(data, job: job, descriptor: descriptor)
        guard try storageIdentity(at: folder.url.lastPathComponent, parent: parent) == folder.identities[""],
              try storageSnapshot(source) == folder.identities else { throw CocoaError(.fileWriteUnknown) }
        // macOS renameatx_np(RENAME_EXCL): atomic move, never replace an existing destination.
        guard Darwin.renameatx_np(parent, folder.url.lastPathComponent, descriptor, "payload", UInt32(RENAME_EXCL)) == 0 else {
            throw storagePOSIXError(folder.url)
        }
        guard Darwin.fsync(parent) == 0, Darwin.fsync(descriptor) == 0 else { throw storagePOSIXError(job) }
        guard try storageIdentity(at: "payload", parent: descriptor) == folder.identities[""] else {
            // A replacement is preserved in quarantine, never recursively deleted.
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: job.path])
        }
        return job
    }

    nonisolated private static func publishCleanupManifest(_ data: Data, job: URL, descriptor: Int32) throws {
        // A crash or short write leaves only a pending file; payload is moved only
        // after the complete manifest and its directory entry are durable.
        let file = Darwin.openat(descriptor, "manifest.pending", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard file >= 0 else { throw storagePOSIXError(job) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.renameatx_np(descriptor, "manifest.pending", descriptor, "manifest.json", UInt32(RENAME_EXCL)) == 0,
              Darwin.fsync(descriptor) == 0 else { throw storagePOSIXError(job) }
    }

    nonisolated private static func cleanupDirectoryIdentity(_ job: URL, descriptor: Int32) throws -> StorageIdentity {
        guard cleanupID(job.lastPathComponent) != nil else { throw CocoaError(.fileReadCorruptFile) }
        var directory = stat()
        guard Darwin.fstat(descriptor, &directory) == 0, directory.st_uid == geteuid(),
              directory.st_mode & 0o077 == 0 else { throw CocoaError(.fileReadNoPermission) }
        return StorageIdentity(directory)
    }

    nonisolated private static func abandonedCleanupMetadata(_ job: URL, descriptor: Int32) throws -> [String: StorageIdentity]? {
        _ = try cleanupDirectoryIdentity(job, descriptor: descriptor)
        let names = Set(try storageChildNames(descriptor, at: job))
        // Even an unreadable or symlinked payload must go through manifest validation.
        guard !names.contains("payload") else { return nil }
        guard names.isSubset(of: ["manifest.json", "manifest.pending"]) else { throw CocoaError(.fileReadCorruptFile) }
        var files: [String: StorageIdentity] = [:]
        for name in names {
            var info = stat()
            guard Darwin.fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw storagePOSIXError(job) }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_size >= 0 else { throw CocoaError(.fileReadCorruptFile) }
            files[name] = StorageIdentity(info)
        }
        return files
    }

    nonisolated private static func cleanupManifest(_ job: URL, descriptor: Int32) throws -> CleanupManifest {
        let identity = try cleanupDirectoryIdentity(job, descriptor: descriptor)
        let names = Set(try storageChildNames(descriptor, at: job))
        guard names.isSubset(of: ["manifest.json", "payload"]), names.contains("manifest.json") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let file = Darwin.openat(descriptor, "manifest.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw storagePOSIXError(job) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(file, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_size <= 16 * 1_024 * 1_024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let manifest = try JSONDecoder().decode(CleanupManifest.self, from: handle.readToEnd() ?? Data())
        guard manifest.format == 1, manifest.directory == identity,
              manifest.appName == Bundle.main.bundleURL.lastPathComponent,
              let version = storageVersion(manifest.version), let current = AppVersion(AppInfo.releaseVersion), version <= current,
              manifest.identities[""]?.type == mode_t(S_IFDIR) else { throw CocoaError(.fileReadCorruptFile) }
        return manifest
    }

    nonisolated private static func cleanupSnapshot(_ job: URL, descriptor: Int32, manifest: CleanupManifest) throws -> [String: StorageIdentity] {
        let payload = Darwin.openat(descriptor, "payload", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if payload < 0 {
            if errno == ENOENT { return [:] }
            throw storagePOSIXError(job)
        }
        defer { Darwin.close(payload) }
        let snapshot = try storageSnapshot(payload)
        guard snapshot.allSatisfy({ manifest.identities[$0.key] == $0.value }) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: job.path])
        }
        return snapshot
    }

    nonisolated private static func cleanupBytes(_ job: URL) throws -> Int64 {
        let descriptor = try openStorageDirectory(job)
        defer { Darwin.close(descriptor) }
        if let files = try abandonedCleanupMetadata(job, descriptor: descriptor) {
            return try files.values.reduce(Int64(0)) { try addStorageBytes($0, $1.size, at: job) }
        }
        let manifest = try cleanupManifest(job, descriptor: descriptor)
        return try cleanupSnapshot(job, descriptor: descriptor, manifest: manifest).values.reduce(Int64(0)) {
            try addStorageBytes($0, $1.type == mode_t(S_IFREG) ? $1.size : 0, at: job)
        }
    }

    nonisolated private static func resumeCleanup(_ job: URL) throws {
        let parent = try openStorageDirectory(job.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let descriptor = Darwin.openat(parent, job.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw storagePOSIXError(job) }
        defer { Darwin.close(descriptor) }
        let identity = try cleanupDirectoryIdentity(job, descriptor: descriptor)
        if var files = try abandonedCleanupMetadata(job, descriptor: descriptor) {
            for name in files.keys.sorted() {
                guard try storageIdentity(at: job.lastPathComponent, parent: parent) == identity,
                      try abandonedCleanupMetadata(job, descriptor: descriptor) == files else { throw CocoaError(.fileWriteUnknown) }
                guard Darwin.unlinkat(descriptor, name, 0) == 0 else { throw storagePOSIXError(job) }
                files.removeValue(forKey: name)
            }
            guard try storageIdentity(at: job.lastPathComponent, parent: parent) == identity,
                  try storageChildNames(descriptor, at: job).isEmpty,
                  Darwin.unlinkat(parent, job.lastPathComponent, AT_REMOVEDIR) == 0 else { throw storagePOSIXError(job) }
            return
        }
        let manifest = try cleanupManifest(job, descriptor: descriptor)
        let snapshot = try cleanupSnapshot(job, descriptor: descriptor, manifest: manifest)
        if !snapshot.isEmpty {
            try removeStorageEntry(job.appendingPathComponent("payload"), parent: descriptor,
                                   device: manifest.directory.device, allowsLink: false, expected: manifest.identities)
        }
        guard Set(try storageChildNames(descriptor, at: job)) == ["manifest.json"],
              try storageIdentity(at: job.lastPathComponent, parent: parent) == manifest.directory else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard Darwin.unlinkat(descriptor, "manifest.json", 0) == 0,
              Darwin.unlinkat(parent, job.lastPathComponent, AT_REMOVEDIR) == 0 else { throw storagePOSIXError(job) }
    }

    nonisolated private static func removeStorageFolder(_ folder: StorageFolder, appName: String) throws {
        try resumeCleanup(quarantineStorageFolder(folder, appName: appName))
    }

    // POSIX unlinkat removes a symlink, never its target; openat(O_NOFOLLOW) prevents descending through one.
    // https://pubs.opengroup.org/onlinepubs/9799919799/functions/unlink.html
    nonisolated private static func removeStorageEntry(
        _ url: URL, parent: Int32, device: dev_t, allowsLink: Bool,
        expected: [String: StorageIdentity], relative: String = ""
    ) throws {
        let name = url.lastPathComponent
        guard !name.hasSuffix(".previous") else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        var info = stat()
        guard Darwin.fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw storagePOSIXError(url) }
        guard info.st_dev == device, expected[relative] == StorageIdentity(info) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        let type = info.st_mode & mode_t(S_IFMT)
        if type == mode_t(S_IFDIR) {
            let descriptor = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw storagePOSIXError(url) }
            defer { Darwin.close(descriptor) }
            var opened = stat()
            guard Darwin.fstat(descriptor, &opened) == 0 else { throw storagePOSIXError(url) }
            guard opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            let names = try storageChildNames(descriptor, at: url)
            for child in names {
                try removeStorageEntry(url.appendingPathComponent(child), parent: descriptor, device: device,
                                       allowsLink: true, expected: expected,
                                       relative: relative.isEmpty ? child : relative + "/" + child)
            }
            var remaining = stat()
            guard Darwin.fstatat(parent, name, &remaining, AT_SYMLINK_NOFOLLOW) == 0 else { throw storagePOSIXError(url) }
            guard remaining.st_dev == info.st_dev, remaining.st_ino == info.st_ino else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            guard Darwin.unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw storagePOSIXError(url) }
        } else {
            guard allowsLink,
                  (type == mode_t(S_IFREG) && info.st_nlink == 1) || type == mode_t(S_IFLNK) else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
            }
            guard Darwin.unlinkat(parent, name, 0) == 0 else { throw storagePOSIXError(url) }
        }
    }

    nonisolated private static func storageChildNames(_ descriptor: Int32, at url: URL) throws -> [String] {
        let copy = Darwin.openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard copy >= 0 else { throw storagePOSIXError(url) }
        guard let directory = Darwin.fdopendir(copy) else {
            let error = storagePOSIXError(url)
            Darwin.close(copy)
            throw error
        }
        defer { Darwin.closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = Darwin.readdir(directory) else {
                if errno != 0 { throw storagePOSIXError(url) }
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(while: { $0 != 0 }), encoding: .utf8)
            }
            guard let name else { throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: url.path]) }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    nonisolated private static func storagePOSIXError(_ url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
    }

    nonisolated private static func addStorageBytes(_ lhs: Int64, _ rhs: Int64, at url: URL) throws -> Int64 {
        let (bytes, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: url.path]) }
        return bytes
    }

    /// Off hands the update back to the manual button; a staged copy stays on disk and is
    /// reused if the setting comes back on.
    func autoUpdateSettingChanged() {
        if !automaticEnabled {
            deferredPreparation = nil
            prepareTask?.cancel()
            if case .downloading = autoUpdate {} else { autoUpdate = .idle }
        }
        scheduleIdleInstall()
    }

    func updateChannelChanged(to channel: UpdateChannel) {
        let current = AppVersion(AppInfo.releaseVersion)
        func isEligible(_ version: String) -> Bool {
            guard let current, let target = AppVersion(version) else { return false }
            return target.isEligibleUpdate(over: current, channel: channel)
        }
        if let pending = deferredPreparation, !isEligible(pending.version) {
            deferredPreparation = nil
        }
        if let installing = installingVersion, !isEligible(installing) {
            installTask?.cancel()
        }
        switch autoUpdate {
        case .idle:
            break
        case .downloading(let version), .ready(let version), .failed(let version, _):
            if !isEligible(version) {
                prepareTask?.cancel()
                autoUpdate = .idle
            }
        }
        scheduleIdleInstall()
    }

    private func scheduleIdleInstall() {
        idleTimer?.cancel()
        idleTimer = nil
        guard automaticEnabled, !handedOff, !isClearingStorage, AppInfo.allowsAppUpdates, !CaptureRun.isEnabled,
              case .ready = autoUpdate else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + max(WindowManager.shared.model.secondsUntilInputIdle, 300), leeway: .seconds(15))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.installWhenIdle() }
        }
        idleTimer = timer
        timer.resume()
    }

    private func installWhenIdle() {
        idleTimer?.cancel()
        idleTimer = nil
        guard automaticEnabled, !handedOff, !isPoweringOff, !isClearingStorage,
              case .ready(let version) = autoUpdate else { return }
        guard let current = AppVersion(AppInfo.releaseVersion),
              AppVersion(version)?.isEligibleUpdate(over: current, channel: updateChannel) == true else {
            autoUpdate = .idle
            return
        }
        guard WindowManager.shared.model.isIdleForUpdate else { scheduleIdleInstall(); return }
        do {
            try handOff(staged: stagedApp(version), version: version, silent: true)
        } catch {
            autoUpdate = .failed(version: version, reason: .install)
        }
    }

    func prepareInBackground(_ release: AvailableUpdate) {
        let channel = AppVersion.Channel.resolved(from: UserDefaults.standard.string(forKey: AppVersion.Channel.defaultsKey))
        guard automaticEnabled, AppInfo.allowsAppUpdates, !CaptureRun.isEnabled,
              installTask == nil, !handedOff,
              let version = AppVersion(release.version), let current = AppVersion(AppInfo.releaseVersion),
              version.isEligibleUpdate(over: current, channel: channel), !release.version.contains("/"), release.version != ".." else { return }
        if isClearingStorage {
            if let pending = deferredPreparation, let queued = AppVersion(pending.version),
               queued.isEligibleUpdate(over: current, channel: channel), queued >= version { return }
            deferredPreparation = release
            return
        }
        if prepareTask != nil {
            if case .downloading(let active) = autoUpdate, let activeVersion = AppVersion(active) {
                if activeVersion == version { return }
                if activeVersion < version || !activeVersion.isEligibleUpdate(over: current, channel: channel) {
                    prepareTask?.cancel()
                } else {
                    return
                }
            }
            if let pending = deferredPreparation, let queued = AppVersion(pending.version),
               queued.isEligibleUpdate(over: current, channel: channel), queued >= version { return }
            deferredPreparation = release
            return
        }
        if case .ready(let ready) = autoUpdate, let existing = AppVersion(ready),
           existing.isEligibleUpdate(over: current, channel: channel), existing >= version { return }
        autoUpdate = .downloading(version: release.version)
        prepareTask = Task { [self] in
            defer {
                prepareTask = nil
                if !isClearingStorage, let pending = deferredPreparation {
                    deferredPreparation = nil
                    prepareInBackground(pending)
                }
            }
            var image: URL?
            var temporary: URL?
            var failure: AutoUpdateFailure = .download
            defer {
                if let image { try? FileManager.default.removeItem(at: image) }
                if let temporary { try? FileManager.default.removeItem(at: temporary.deletingLastPathComponent()) }
            }
            do {
                // A copy staged before a relaunch is reused once it verifies again.
                let existing = stagedApp(release.version)
                if FileManager.default.fileExists(atPath: existing.path),
                   (try? await Task.detached(priority: .background) { try Self.verifySignature(of: existing) }.value) != nil,
                   Bundle(url: existing).flatMap({ AppInfo.releaseVersion(in: $0) }) == release.version {
                    try Task.checkCancellation()
                    let activeChannel = AppVersion.Channel.resolved(from: UserDefaults.standard.string(forKey: AppVersion.Channel.defaultsKey))
                    guard version.isEligibleUpdate(over: current, channel: activeChannel) else { throw CancellationError() }
                    autoUpdate = .ready(version: release.version)
                    return
                }
                let slowPolicy: SlowDownloadPolicy? = release.fallbackDownloadURL != nil ? .fallbackDefault : nil
                do { image = try await download(release.downloadURL, reportsProgress: false, slowTransferPolicy: slowPolicy) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    try Task.checkCancellation()
                    guard let fallback = release.fallbackDownloadURL else { throw error }
                    image = try await download(fallback, reportsProgress: false)
                }
                try Task.checkCancellation()
                failure = .verification
                guard let image else { throw CancellationError() }
                if let expected = release.sha256 {
                    guard try await Task.detached(priority: .background) { try await Self.checksum(of: image) }.value == expected else {
                        throw UpdateInstallError("Checksum mismatch")
                    }
                }
                let staged = try await stage(image: image, expectedVersion: release.version, background: true)
                temporary = staged
                try Task.checkCancellation()
                let activeChannel = AppVersion.Channel.resolved(from: UserDefaults.standard.string(forKey: AppVersion.Channel.defaultsKey))
                guard automaticEnabled, version.isEligibleUpdate(over: current, channel: activeChannel) else { throw CancellationError() }
                let destination = stagedApp(release.version)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.moveItem(at: staged, to: destination)
                autoUpdate = .ready(version: release.version)
            } catch {
                if Task.isCancelled || error is CancellationError { autoUpdate = .idle }
                else { autoUpdate = .failed(version: release.version, reason: failure) }
            }
        }
    }

    @discardableResult
    func installStagedOnQuit() -> Bool {
        guard automaticEnabled, AppInfo.allowsAppUpdates, !CaptureRun.isEnabled, !handedOff, !isPoweringOff, !isClearingStorage,
              case .ready(let version) = autoUpdate else { return false }
        guard let current = AppVersion(AppInfo.releaseVersion),
              AppVersion(version)?.isEligibleUpdate(over: current, channel: updateChannel) == true else {
            autoUpdate = .idle
            return false
        }
        do {
            try handOff(staged: stagedApp(version), version: version, relaunch: false)
            return true
        } catch {
            autoUpdate = .failed(version: version, reason: .install)
            return false
        }
    }

    private func reverifyStaged(_ version: String) throws {
        let app = stagedApp(version)
        try Self.verifySignature(of: app)
        guard Bundle(url: app).flatMap({ AppInfo.releaseVersion(in: $0) }) == version else {
            throw UpdateInstallError("Staged version mismatch")
        }
    }

    func restartToInstallStaged() {
        guard AppInfo.allowsAppUpdates, !CaptureRun.isEnabled, !handedOff, !isClearingStorage,
              installTask == nil, case .ready(let version) = autoUpdate else { return }
        guard let current = AppVersion(AppInfo.releaseVersion),
              AppVersion(version)?.isEligibleUpdate(over: current, channel: updateChannel) == true else {
            autoUpdate = .idle
            return
        }
        let model = WindowManager.shared.model
        model.updateTaskSleepPrevention()
        guard !model.hasActiveTurns else { return }
        do {
            try reverifyStaged(version)
            progress.begin()
            try handOff(staged: stagedApp(version), version: version)
        } catch {
            progress.fail()
            autoUpdate = .failed(version: version, reason: .install)
        }
    }

    /// The relaunch after an install: true once, when the running version is the one the
    /// install promised. A stale marker (the swap failed) is dropped silently; the About page
    /// then simply offers the update again.
    func consumeRelaunchMarker() -> Bool {
        let defaults = UserDefaults.standard
        guard let pending = defaults.string(forKey: Self.relaunchVersionKey) else { return false }
        silentRelaunch = defaults.bool(forKey: Self.silentKey)
        restoredThreadID = defaults.string(forKey: Self.threadKey).flatMap(UUID.init(uuidString:))
        restoreMainWindow = defaults.bool(forKey: Self.visibleKey)
        for key in [Self.relaunchVersionKey, Self.silentKey, Self.threadKey, Self.visibleKey] {
            defaults.removeObject(forKey: key)
        }
        return pending == AppInfo.version
    }

    func install(_ update: AvailableUpdate) {
        guard installTask == nil, prepareTask == nil, !handedOff, !isClearingStorage, AppInfo.allowsAppUpdates, !CaptureRun.isEnabled else { return }
        guard let target = AppVersion(update.version), let current = AppVersion(AppInfo.releaseVersion),
              target.isEligibleUpdate(over: current, channel: updateChannel) else { return }
        installingVersion = update.version
        installTask = Task { [self] in
            defer {
                installTask = nil
                installingVersion = nil
            }
            progress.begin()
            var downloadedImage: URL?
            defer {
                if let downloadedImage { try? FileManager.default.removeItem(at: downloadedImage) }
            }
            do {
                let image: URL
                let slowPolicy: SlowDownloadPolicy? = update.fallbackDownloadURL != nil ? .fallbackDefault : nil
                do {
                    image = try await download(update.downloadURL, slowTransferPolicy: slowPolicy)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard let fallback = update.fallbackDownloadURL else { throw error }
                    UpdateInstallProgress.shared.noteDownloadProgress(0)
                    image = try await download(fallback)
                }
                downloadedImage = image
                try Task.checkCancellation()
                progress.beginVerification()
                if let expected = update.sha256 {
                    do {
                        guard try await Self.checksum(of: image) == expected else {
                            throw UpdateInstallError(Chrome.localized("The update download failed its checksum check."))
                        }
                    } catch {
                        try? FileManager.default.removeItem(at: image)
                        throw error
                    }
                }
                try Task.checkCancellation()
                let staged = try await stage(image: image, expectedVersion: update.version)
                do {
                    try Task.checkCancellation()
                    progress.beginStaging()
                    let model = WindowManager.shared.model
                    model.updateTaskSleepPrevention()
                    guard !model.hasActiveTurns else {
                        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                        progress.fail()
                        return
                    }
                    guard target.isEligibleUpdate(over: current, channel: updateChannel) else {
                        throw CancellationError()
                    }
                    try handOff(staged: staged, version: update.version)
                } catch {
                    try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                    throw error
                }
            } catch is CancellationError {
                progress.fail()
            } catch {
                progress.fail()
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = Chrome.localized("Update failed")
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
    }

    // MARK: - Download

    private func download(_ url: URL, reportsProgress: Bool = true, slowTransferPolicy: SlowDownloadPolicy? = nil) async throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appending(path: "TivanoUpdate-\(UUID().uuidString).dmg")
        let downloader = Downloader(slowTransferPolicy: slowTransferPolicy) { fraction in
            if reportsProgress { Task { @MainActor in UpdateInstallProgress.shared.noteDownloadProgress(fraction) } }
        }
        try await downloader.download(url, to: destination, background: !reportsProgress)
        return destination
    }

    // MARK: - Verify and stage

    @concurrent
    private static func checksum(of image: URL) async throws -> String {
        let stream = try FileHandle(forReadingFrom: image)
        defer { try? stream.close() }
        var hash = SHA256()
        while let chunk = try stream.read(upToCount: 1_048_576), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func stage(image: URL, expectedVersion: String, background: Bool = false) async throws -> URL {
        let staging = FileManager.default.temporaryDirectory
            .appending(path: "TivanoUpdate-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var completed = false
        defer {
            if !completed { try? FileManager.default.removeItem(at: staging) }
        }
        let mount = staging.appending(path: "image", directoryHint: .isDirectory)
        let attach = try await runStagingTool(
            URL(filePath: "/usr/bin/hdiutil"),
            ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, image.path],
            background: background, timeout: 120
        )
        guard attach.succeeded else {
            throw UpdateInstallError(String(format: Chrome.localized("The downloaded disk image could not be opened. %@"), attach.failureMessage))
        }
        // The copy is what gets checked and installed; the image is let go as soon as it is made.
        let staged = staging.appending(path: Bundle.main.bundleURL.lastPathComponent, directoryHint: .isDirectory)
        let copy: ShellResult
        do {
            let contents = (try? FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil)) ?? []
            guard let source = contents.first(where: { $0.pathExtension == "app" }) else {
                throw UpdateInstallError(Chrome.localized("The disk image holds no app."))
            }
            copy = try await runStagingTool(URL(filePath: "/usr/bin/ditto"), [source.path, staged.path], background: background, timeout: 300)
            _ = try? await runStagingTool(URL(filePath: "/usr/bin/hdiutil"), ["detach", mount.path, "-force"], background: background, timeout: 60)
            try? FileManager.default.removeItem(at: image)
        } catch {
            _ = try? await runStagingTool(URL(filePath: "/usr/bin/hdiutil"), ["detach", mount.path, "-force"], background: background, timeout: 60)
            try? FileManager.default.removeItem(at: image)
            throw error
        }
        guard copy.succeeded else {
            throw UpdateInstallError(String(format: Chrome.localized("The update could not be copied. %@"), copy.failureMessage))
        }
        try await Task.detached(priority: background ? .background : .userInitiated) {
            try Self.verifySignature(of: staged)
        }.value
        let bundle = Bundle(url: staged)
        let version = bundle.flatMap({ AppInfo.releaseVersion(in: $0) })
        guard let version, version == expectedVersion else {
            throw UpdateInstallError(String(format: Chrome.localized("The downloaded app is version %@, not %@."), version ?? Chrome.localized("unknown"), expectedVersion))
        }
        let gatekeeper = try await runStagingTool(URL(filePath: "/usr/sbin/spctl"), ["--assess", "--type", "execute", staged.path], background: background, timeout: 120)
        guard gatekeeper.succeeded else {
            throw UpdateInstallError(String(format: Chrome.localized("Gatekeeper did not accept the downloaded app. %@"), gatekeeper.failureMessage))
        }
        completed = true
        return staged
    }

    private func runStagingTool(_ executable: URL, _ arguments: [String], background: Bool, timeout: TimeInterval) async throws -> ShellResult {
        try await Shell.run(
            background ? URL(filePath: "/usr/sbin/taskpolicy") : executable,
            background ? ["-b", executable.path] + arguments : arguments,
            timeout: timeout
        )
    }

    /// The app must be signed with the team's Developer ID certificate and carry this app's
    /// identifier: anything else is not a Tivano release, whatever it is called.
    /// The installer checks the same requirement again right before the swap.
    nonisolated static var signatureRequirement: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.tivano.Tivano"
        return """
        anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] \
        and certificate leaf[subject.OU] = "\(teamID)" and identifier "\(bundleID)"
        """
    }

    nonisolated static func verifySignature(of appURL: URL) throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode else {
            throw UpdateInstallError(Chrome.localized("The downloaded app is not signed."))
        }
        let text = signatureRequirement
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            throw UpdateInstallError(Chrome.localized("The signature requirement could not be built."))
        }
        var error: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let reason = error?.takeRetainedValue().localizedDescription ?? "OSStatus \(status)"
            throw UpdateInstallError(String(format: Chrome.localized("The downloaded app is not signed for Tivano. %@"), reason))
        }
    }

    // MARK: - Hand off

    /// Starts the installer and quits. The installer waits for this process to end before it
    /// touches the installed app.
    private func handOff(staged: URL, version: String, relaunch: Bool = true, silent: Bool = false) throws {
        guard !isClearingStorage else {
            throw CocoaError(.fileLocking, userInfo: [NSFilePathErrorKey: updatesRoot.path])
        }
        let destination = Bundle.main.bundleURL
        let parent = destination.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateInstallError(String(format: Chrome.localized("Tivano cannot replace itself in %@. Move it to your Applications folder and try again."), parent.path))
        }
        let script = staged.deletingLastPathComponent().appending(path: "install.sh")
        try Self.installerScript.write(to: script, atomically: true, encoding: .utf8)
        let log = staged.deletingLastPathComponent().appending(path: "install.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [
            script.path,
            String(ProcessInfo.processInfo.processIdentifier),
            staged.path,
            destination.path,
            relaunch ? (silent ? "2" : "1") : "0",
            version,
            Self.signatureRequirement,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: log)
        process.standardError = process.standardOutput
        if relaunch {
        guard WindowManager.shared.model.flushForQuit(silently: silent) else {
            if WindowManager.shared.model.localControl.hasPendingMutations {
                throw UpdateInstallError(Chrome.localized("Wait for accepted local-control operations to end before quitting or updating."))
            }
            throw UpdateInstallError(Chrome.localized("Tivano couldn't save your chats. The update was not installed. Resolve the disk error and try again."))
        }
        }
        do { try process.run() }
        catch {
            WindowManager.shared.model.localControl.restoreAfterFailedShutdown()
            throw error
        }
        handedOff = true
        isSilentHandoff = silent
        idleTimer?.cancel()
        idleTimer = nil
        guard relaunch else { return }
        UserDefaults.standard.set(version, forKey: Self.relaunchVersionKey)
        UserDefaults.standard.set(silent, forKey: Self.silentKey)
        UserDefaults.standard.set(WindowManager.shared.model.selectedThreadID?.uuidString, forKey: Self.threadKey)
        UserDefaults.standard.set(WindowManager.shared.isMainVisible, forKey: Self.visibleKey)
        if !silent { progress.noteHandoff() }
        // If the quit is refused the installer gives up on its own; the pill goes back too.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.handoffTimeout))
            guard self.handedOff else { return }
            self.handedOff = false
            self.isSilentHandoff = false
            UserDefaults.standard.removeObject(forKey: Self.relaunchVersionKey)
            WindowManager.shared.model.localControl.restoreAfterFailedShutdown()
            if !silent { UpdateInstallProgress.shared.fail() }
            // The installer deletes staging when it gives up; stop silent quit retries and let the next update check reverify or download again.
            if case .ready(let ready) = self.autoUpdate, self.stagedApp(ready) == staged {
                self.autoUpdate = .failed(version: ready, reason: .install)
            }
            self.scheduleIdleInstall()
        }
        // Do not yield before requesting termination.
        NSApp.terminate(nil)
    }

    /// Waits for the app to quit, swaps the bundles, and opens the new one. A swap that fails
    /// puts the old app back. Everything it was given is cleaned up at the end.
    private nonisolated static let installerScript = """
    #!/bin/sh
    # Tivano update installer: waits for the app to quit, swaps in the update, relaunches.
    trap '' HUP
    PID="$1"; NEW="$2"; DEST="$3"; RELAUNCH="$4"; VERSION="$5"; REQUIREMENT="$6"
    STAGING="$(dirname "$NEW")"
    # Call only after the last child has finished; an EXIT trap can also run on a signal.
    mark_complete() {
      if [ -d "$STAGING" ]; then printf "complete\\n" > "$STAGING/install.complete"; fi
    }
    i=0
    while kill -0 "$PID" 2>/dev/null; do
      sleep 0.25
      i=$((i + 1))
      if [ "$i" -gt 240 ]; then echo "The app did not quit"; rm -rf "$STAGING"; exit 1; fi
    done
    # A staged copy that no longer verifies is left alone and the installed app reopens as it was.
    reopen() {
      if [ "$RELAUNCH" = "1" ]; then open "$DEST"; fi
      if [ "$RELAUNCH" = "2" ]; then open -g "$DEST"; fi
    }
    /usr/sbin/taskpolicy -b /usr/bin/codesign --verify --deep --strict -R="$REQUIREMENT" "$NEW" || { echo "The staged app failed verification"; reopen; mark_complete; exit 1; }
    ACTUAL=$(/usr/sbin/taskpolicy -b /usr/libexec/PlistBuddy -c 'Print :TivanoReleaseVersion' "$NEW/Contents/Info.plist" 2>/dev/null) || ACTUAL=""
    case "$ACTUAL" in
      ""|*'$('* ) ACTUAL=$(/usr/sbin/taskpolicy -b /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$NEW/Contents/Info.plist") || { reopen; mark_complete; exit 1; } ;;
    esac
    [ "$ACTUAL" = "$VERSION" ] || { echo "The staged app is $ACTUAL, not $VERSION"; reopen; mark_complete; exit 1; }
    BACKUP="$(dirname "$DEST")/.$(basename "$DEST").previous"
    rm -rf "$BACKUP"
    if [ -e "$DEST" ]; then
      mv "$DEST" "$BACKUP" || { echo "Could not move the installed app aside"; rm -rf "$STAGING"; reopen; mark_complete; exit 1; }
    fi
    if mv "$NEW" "$DEST"; then
      rm -rf "$BACKUP"
    else
      echo "Could not move the update into place"
      [ -e "$BACKUP" ] && mv "$BACKUP" "$DEST"
      rm -rf "$STAGING"
      reopen
      mark_complete
      exit 1
    fi
    xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
    reopen
    rm -rf "$STAGING"
    mark_complete
    """
}

struct UpdateInstallError: LocalizedError {
    var message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}

struct SlowDownloadPolicy: Sendable, Equatable {
    var gracePeriod: TimeInterval
    var minimumBytesPerSecond: Double
    var minimumRemainingBytes: Int64

    static let fallbackDefault = SlowDownloadPolicy(
        gracePeriod: 5,
        minimumBytesPerSecond: 256 * 1024,
        minimumRemainingBytes: 2 * 1024 * 1024
    )
}

struct SlowDownloadError: Error, Sendable {}

struct SlowDownloadMonitor: Sendable {
    let policy: SlowDownloadPolicy
    private(set) var firstByteAt: TimeInterval?
    private(set) var firstByteBytes: Int64 = 0

    init(policy: SlowDownloadPolicy) {
        self.policy = policy
    }

    mutating func shouldAbortForSlowTransfer(
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64,
        now: TimeInterval
    ) -> Bool {
        guard totalBytesWritten > 0 else { return false }
        if firstByteAt == nil {
            firstByteAt = now
            firstByteBytes = totalBytesWritten
            return false
        }
        let elapsed = now - firstByteAt!
        guard elapsed >= policy.gracePeriod else { return false }
        if totalBytesExpectedToWrite > 0, (totalBytesExpectedToWrite - totalBytesWritten) < policy.minimumRemainingBytes {
            return false
        }
        let measuredBytes = max(0, totalBytesWritten - firstByteBytes)
        return (Double(measuredBytes) / elapsed) < policy.minimumBytesPerSecond
    }
}

/// One download to a file, with byte progress. Kept as a delegate so a large image streams
/// to disk instead of through memory.
///
/// The continuation and the destination share one mutex; the delegate callbacks arrive on
/// URLSession's own queue. The continuation is resumed outside `withLock`.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<URL, Error>?
        var destination: URL?
        var task: URLSessionDownloadTask?
        var slowMonitor: SlowDownloadMonitor?
        var cancelled = false
    }

    private let slowTransferPolicy: SlowDownloadPolicy?
    private let onProgress: @Sendable (Double) -> Void
    private let state: Mutex<State>

    init(slowTransferPolicy: SlowDownloadPolicy? = nil, onProgress: @escaping @Sendable (Double) -> Void) {
        self.slowTransferPolicy = slowTransferPolicy
        self.onProgress = onProgress
        self.state = Mutex(State(slowMonitor: slowTransferPolicy.map(SlowDownloadMonitor.init)))
    }

    func download(_ url: URL, to destination: URL, background: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        if background { configuration.networkServiceType = .background }
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 1800
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("Tivano/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    let task = session.downloadTask(with: request)
                    let start = state.withLock { state in
                        guard !state.cancelled else { return false }
                        state.continuation = continuation
                        state.destination = destination
                        state.task = task
                        return true
                    }
                    if start {
                        task.resume()
                    } else {
                        task.cancel()
                        continuation.resume(throwing: CancellationError())
                    }
                }
                try Task.checkCancellation()
            } onCancel: {
                self.cancel()
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private func cancel() {
        let pending = state.withLock { state in
            state.cancelled = true
            let pending = (state.task, state.continuation)
            state.task = nil
            state.continuation = nil
            return pending
        }
        pending.0?.cancel()
        pending.1?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<URL, Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<URL, Error>? in
            defer { state.continuation = nil; state.task = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url, let redirected = request.url,
              redirected.scheme == "https", redirected.port == nil || redirected.port == 443 else {
            completionHandler(nil)
            return
        }
        if original.host == "elijah.ac.cn" {
            // The static mirror has no legitimate redirects; use the other origin instead.
            completionHandler(nil)
        } else if original.host == "github.com" {
            let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com", "github-releases.githubusercontent.com"]
            completionHandler(hosts.contains(redirected.host ?? "") ? request : nil)
        } else {
            completionHandler(redirected.host == original.host ? request : nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let outcome = state.withLock { state -> (shouldReport: Bool, abort: (URLSessionDownloadTask?, CheckedContinuation<URL, Error>?)?) in
            guard !state.cancelled && state.continuation != nil else { return (false, nil) }
            if state.slowMonitor?.shouldAbortForSlowTransfer(
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite,
                now: ProcessInfo.processInfo.systemUptime
            ) == true {
                state.cancelled = true
                let pending = (state.task, state.continuation)
                state.task = nil
                state.continuation = nil
                return (false, pending)
            }
            return (true, nil)
        }
        if let (task, continuation) = outcome.abort {
            task?.cancel()
            continuation?.resume(throwing: SlowDownloadError())
            return
        }
        guard outcome.shouldReport else { return }
        guard totalBytesExpectedToWrite > 0 else {
            onProgress(0)
            return
        }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Serialize the file handoff with cancellation, but resume outside the lock.
        // Otherwise cancel could clean up before this callback moves the file into place.
        let completed = state.withLock { state -> (CheckedContinuation<URL, Error>, Result<URL, Error>)? in
            guard !state.cancelled, let continuation = state.continuation,
                  let destination = state.destination else { return nil }
            defer { state.continuation = nil; state.task = nil }
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return (continuation, .failure(UpdateInstallError(String(format: Chrome.localized("The download failed with HTTP %d."), http.statusCode))))
            }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
                return (continuation, .success(destination))
            } catch {
                return (continuation, .failure(error))
            }
        }
        if let (continuation, result) = completed { continuation.resume(with: result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if (error as NSError).code == NSURLErrorCancelled, (error as NSError).domain == NSURLErrorDomain {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(UpdateInstallError(String(format: Chrome.localized("The update could not be downloaded. %@"), error.localizedDescription))))
            }
        }
    }
}
