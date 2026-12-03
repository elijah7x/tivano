import Foundation
import Darwin

/// Append-only JSONL persistence for a Tivano Code session transcript.
///
/// Each line encodes either an `AgentMessage` or a `CompactionEntry` as compact single-line JSON.
/// When `isEphemeral` is true, records stay in memory and no directory or file is touched.
actor ThreadTranscriptStore {
    private enum Record: Codable {
        case message(AgentMessage)
        case compaction(CompactionEntry)
    }

    let sessionID: String
    let isEphemeral: Bool
    let fileURL: URL

    private let directoryURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var ephemeralMessages: [AgentMessage] = []
    private var ephemeralCompactions: [CompactionEntry] = []

    init(sessionID: String, isEphemeral: Bool, rootDirectory: URL? = nil) {
        self.sessionID = sessionID
        self.isEphemeral = isEphemeral

        let base = rootDirectory ?? StoragePaths.root.appendingPathComponent("tivano-code/sessions", isDirectory: true)
        self.directoryURL = base
        self.fileURL = base.appendingPathComponent("\(Self.sanitizeSessionID(sessionID)).jsonl", isDirectory: false)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    func load(fallbackTranscript: [TranscriptMessage] = []) throws -> (messages: [AgentMessage], latestCompaction: CompactionEntry?) {
        if isEphemeral {
            if ephemeralMessages.isEmpty && ephemeralCompactions.isEmpty && !fallbackTranscript.isEmpty {
                ephemeralMessages = Self.bootstrapMessages(from: fallbackTranscript)
            }
            return (ephemeralMessages, ephemeralCompactions.last)
        }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            guard !fallbackTranscript.isEmpty else { return ([], nil) }
            let bootstrapped = Self.bootstrapMessages(from: fallbackTranscript)
            for message in bootstrapped {
                try appendRecord(.message(message))
            }
            return (bootstrapped, nil)
        }

        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { return ([], nil) }

        let rawLines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        var nonEmptyLines: [Data] = []
        nonEmptyLines.reserveCapacity(rawLines.count)
        for slice in rawLines {
            var line = Data(slice)
            if line.last == 0x0D { line.removeLast() }
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { continue }
            nonEmptyLines.append(line)
        }

        var messages: [AgentMessage] = []
        var latestCompaction: CompactionEntry?
        var validLines: [Data] = []
        validLines.reserveCapacity(nonEmptyLines.count)
        var droppedCorruptTail = false
        var droppedCorruptMiddle = false
        var firstMiddleError: Error?

        for (index, lineData) in nonEmptyLines.enumerated() {
            do {
                let record = try decoder.decode(Record.self, from: lineData)
                switch record {
                case .message(let message):
                    messages.append(message)
                case .compaction(let entry):
                    latestCompaction = entry
                }
                validLines.append(lineData)
            } catch {
                if index == nonEmptyLines.count - 1 {
                    // A crash mid-append can leave a truncated final line; drop only that tail line.
                    droppedCorruptTail = true
                    break
                }
                droppedCorruptMiddle = true
                if firstMiddleError == nil {
                    firstMiddleError = error
                }
            }
        }

        if droppedCorruptMiddle {
            // Preserve the untouched damaged file before salvaging or replacing it.
            try quarantineOriginalFile()
            if validLines.isEmpty {
                guard !fallbackTranscript.isEmpty else {
                    throw firstMiddleError ?? CocoaError(.coderReadCorrupt)
                }
                let bootstrapped = Self.bootstrapMessages(from: fallbackTranscript)
                let encoded = try bootstrapped.map { try encoder.encode(Record.message($0)) }
                try rewriteValidLines(encoded)
                return (bootstrapped, nil)
            }
            try rewriteValidLines(validLines)
            return (messages, latestCompaction)
        }

        if droppedCorruptTail || data.last != 0x0A {
            try rewriteValidLines(validLines)
        }
        return (messages, latestCompaction)
    }

    func appendMessage(_ message: AgentMessage) throws {
        if isEphemeral {
            ephemeralMessages.append(message)
            return
        }
        try appendRecord(.message(message))
    }

    func appendCompaction(_ entry: CompactionEntry) throws {
        if isEphemeral {
            ephemeralCompactions.append(entry)
            return
        }
        try appendRecord(.compaction(entry))
    }

    // MARK: - Helpers

    private func appendRecord(_ record: Record) throws {
        var line = try encoder.encode(record)
        line.append(0x0A)

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }

        _ = fchmod(fd, mode_t(0o600))

        try line.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                offset += written
                remaining -= written
            }
        }
    }

    private func quarantineOriginalFile() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let quarantineURL = directoryURL.appendingPathComponent("\(stem).corrupt-\(stamp)-\(suffix).jsonl", isDirectory: false)
        try FileManager.default.copyItem(at: fileURL, to: quarantineURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: quarantineURL.path)
    }

    private func rewriteValidLines(_ validLines: [Data]) throws {
        var combined = Data()
        for line in validLines {
            combined.append(line)
            combined.append(0x0A)
        }
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tempURL = directoryURL.appendingPathComponent(".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString.lowercased())", isDirectory: false)
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            _ = fchmod(fd, mode_t(0o600))
            try combined.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var remaining = rawBuffer.count
                var offset = 0
                while remaining > 0 {
                    let written = write(fd, baseAddress.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    offset += written
                    remaining -= written
                }
            }
            close(fd)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tempURL)
        } catch {
            close(fd)
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    nonisolated static func copyIfPresent(fromSessionID sourceID: String, toSessionID targetID: String, rootDirectory: URL? = nil) throws {
        let base = rootDirectory ?? StoragePaths.root.appendingPathComponent("tivano-code/sessions", isDirectory: true)
        let src = base.appendingPathComponent("\(sanitizeSessionID(sourceID)).jsonl", isDirectory: false)
        let dst = base.appendingPathComponent("\(sanitizeSessionID(targetID)).jsonl", isDirectory: false)
        guard src != dst, FileManager.default.fileExists(atPath: src.path) else { return }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: dst.path) {
            try FileManager.default.removeItem(at: dst)
        }
        try FileManager.default.copyItem(at: src, to: dst)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
    }

    nonisolated static func deleteTranscripts(
        threadIDs: Set<UUID>,
        sessionIDs: Set<String> = [],
        keepingSessionID: String? = nil,
        rootDirectory: URL? = nil
    ) {
        let base = rootDirectory ?? StoragePaths.root.appendingPathComponent("tivano-code/sessions", isDirectory: true)
        let fm = FileManager.default
        let keptFile = keepingSessionID.map { "\(sanitizeSessionID($0)).jsonl" }

        for sid in sessionIDs {
            let fileName = "\(sanitizeSessionID(sid)).jsonl"
            guard fileName != keptFile else { continue }
            try? fm.removeItem(at: base.appendingPathComponent(fileName, isDirectory: false))
        }

        guard !threadIDs.isEmpty,
              let entries = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return }
        let prefixes = threadIDs.map { $0.uuidString.lowercased() }
        for url in entries where url.pathExtension == "jsonl" {
            let fileName = url.lastPathComponent
            guard fileName != keptFile else { continue }
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if prefixes.contains(where: { stem == $0 || stem.hasPrefix($0 + "-") || stem.hasPrefix($0 + "_") }) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static func bootstrapMessages(from fallbackTranscript: [TranscriptMessage]) -> [AgentMessage] {
        let baseDate = Date()
        return fallbackTranscript.enumerated().map { offset, item in
            AgentMessage(
                id: UUID(),
                timestamp: baseDate.addingTimeInterval(TimeInterval(offset) * 0.001),
                role: item.role == .user ? .user : .assistant,
                blocks: [.text(item.text)]
            )
        }
    }

    static func sanitizeSessionID(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var sanitized = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        while sanitized.hasPrefix(".") {
            sanitized.removeFirst()
        }
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if sanitized.count > 128 {
            sanitized = String(sanitized.prefix(128))
        }
        return sanitized.isEmpty ? "session" : sanitized
    }
}
