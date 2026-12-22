import Foundation

// Hydra 2.0: the shared vocabulary of Hydra jobs. See docs/hydra2.md.

/// The job a head belongs to, fixed when its delegation block was dispatched.
/// A delayed head takes its batch's stamp, never the lead's current job.
struct HydraJobStamp: Hashable, Sendable {
    var jobID: UUID?
}

/// Tracks whether the lead's active transcript still carries Hydra/Chimera policy
/// instructions and whether the one-time disabled notice has already been sent.
struct HydraDisabledNoticeState: Equatable, Sendable {
    private(set) var transcriptHasPolicy = false
    private(set) var noticeSent = false

    mutating func sessionInstalled(hasPriorTranscript: Bool, threadHasHydraHistory: Bool) {
        if !hasPriorTranscript {
            transcriptHasPolicy = false
            return
        }
        if threadHasHydraHistory && !noticeSent {
            transcriptHasPolicy = true
        }
    }

    func shouldPrependNotice(hydraOn: Bool) -> Bool {
        !hydraOn && transcriptHasPolicy && !noticeSent
    }

    mutating func recordHydraTurnSent() {
        transcriptHasPolicy = true
        noticeSent = false
    }

    mutating func recordDisabledNoticeSent() {
        transcriptHasPolicy = false
        noticeSent = true
    }

    /// Re-arms the notice when the turn that carried it fails before or during delivery.
    mutating func revertFailedDisabledNotice() {
        transcriptHasPolicy = true
        noticeSent = false
    }

    /// Clears delivered-notice tracking when the conversation is rewound via revert/edit.
    mutating func resetForRevert() {
        transcriptHasPolicy = false
        noticeSent = false
    }
}

/// How a v2 job ends: the lead answered, or its last turn failed, was stopped, or
/// Hydra was switched off under it.
enum HydraJobEnding: String, Codable, Sendable {
    case completed
    case interrupted
    case hydraOff
    case recovered
}

/// How readily the lead hands work to heads. Restrained delegates only for parallel
/// pieces or heavy reading; active also sends bounded mechanical work out, even one
/// piece.
enum HydraTilt: String, Codable, CaseIterable, Hashable, Sendable {
    case restrained
    case active
    /// Heads take nearly every part the lead can brief; the lead plans, integrates and
    /// checks.
    case aggressive
}

/// The three lines every v2 head ends its report with. Nil fields mean the head wrote
/// "none"; a report without the lines parses to nil and the raw reply stands alone.
struct HydraReportNotes: Codable, Hashable, Sendable {
    var deviations: String?
    var unfinished: String?
    var uncertain: String?

    /// Whether the head flagged anything the lead should look at first.
    var flagsSomething: Bool { deviations != nil || unfinished != nil || uncertain != nil }

    static let labels = ["Deviations", "Unfinished", "Uncertain"]

    private static let trailingDotsAndSpaces = CharacterSet(charactersIn: ". ")
    private static let noneValues: Set<String> = ["none", "n/a", "无", "没有"]

    /// Bounded two-generation cache keyed by exact reply text, cleared on memory
    /// pressure so repeated lookups (finish callbacks, popover rendering) parse once.
    /// Self-contained on `Foundation` so standalone Core model checks compile without
    /// `RecentCache.swift` or `MemoryPressure.swift`.
    private final class ParseCache: @unchecked Sendable {
        static let shared = ParseCache()

        private struct Entry {
            var value: HydraReportNotes?
            var cost: Int
        }

        private let lock = NSLock()
        private let limit = 256
        private let costLimit = 3 * 1_024 * 1_024
        private let entryCostLimit = 1 * 1_024 * 1_024
        private var current: [String: Entry] = [:]
        private var previous: [String: Entry] = [:]
        private var currentCost = 0
        private var previousCost = 0
        private var memoryPressureObserver: (any NSObjectProtocol)?

        private init() {}

        func parse(_ reply: String) -> HydraReportNotes? {
            lock.lock()
            armMemoryPressureLocked()
            if let hit = current[reply] {
                lock.unlock()
                return hit.value
            }
            if let hit = previous.removeValue(forKey: reply) {
                previousCost -= hit.cost
                insertLocked(hit.value, for: reply, cost: hit.cost)
                lock.unlock()
                return hit.value
            }
            lock.unlock()

            let parsed = HydraReportNotes.parseUncached(reply)
            let cost = max(64, reply.utf8.count * 3)
            lock.lock()
            insertLocked(parsed, for: reply, cost: cost)
            lock.unlock()
            return parsed
        }

        private func armMemoryPressureLocked() {
            guard memoryPressureObserver == nil else { return }
            memoryPressureObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("TivanoMemoryPressure"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.clear()
            }
        }

        private func clear() {
            lock.lock()
            current.removeAll()
            previous.removeAll()
            currentCost = 0
            previousCost = 0
            lock.unlock()
        }

        private func insertLocked(_ value: HydraReportNotes?, for key: String, cost: Int) {
            if let removed = current.removeValue(forKey: key) { currentCost -= removed.cost }
            if let removed = previous.removeValue(forKey: key) { previousCost -= removed.cost }
            let cost = max(0, cost)
            guard cost <= min(costLimit, entryCostLimit) else { return }
            if current.count >= limit || currentCost > costLimit - cost {
                previous = current
                previousCost = currentCost
                current = [:]
                current.reserveCapacity(limit)
                currentCost = 0
            }
            if previousCost > costLimit - currentCost - cost {
                previous.removeAll(keepingCapacity: true)
                previousCost = 0
            }
            current[key] = Entry(value: value, cost: cost)
            currentCost += cost
        }
    }

    /// Reads the `Deviations:` / `Unfinished:` / `Uncertain:` lines anywhere in a reply,
    /// case-insensitive, markdown bullets and bold allowed; a value runs until the next
    /// label or the end. Nil unless all three labels are present.
    static func parse(_ reply: String) -> HydraReportNotes? {
        guard !reply.isEmpty else { return nil }
        return ParseCache.shared.parse(reply)
    }

    private static func parseUncached(_ reply: String) -> HydraReportNotes? {
        var found: [String: [String]] = [:]
        var current: String?
        var index = reply.startIndex
        let end = reply.endIndex
        while index < end {
            var lineEnd = index
            while lineEnd < end, !reply[lineEnd].isNewline {
                reply.formIndex(after: &lineEnd)
            }
            let raw = reply[index..<lineEnd]
            if lineEnd < end {
                reply.formIndex(after: &lineEnd)
            }
            index = lineEnd

            let trimmed = trimWhitespaceAndBullets(raw)
            if current == nil {
                guard let first = trimmed.utf8.first,
                      first == UInt8(ascii: "d") || first == UInt8(ascii: "D")
                        || first == UInt8(ascii: "u") || first == UInt8(ascii: "U") else {
                    continue
                }
            } else if trimmed.isEmpty {
                current = nil
                continue
            }

            let hasStar = trimmed.contains("*")
            if hasStar {
                let line = trimmed.replacingOccurrences(of: "**", with: "")
                if let label = matchedLabel(in: line) {
                    current = label
                    found[label] = [String(line.dropFirst(label.count + 1)).trimmed]
                } else if let label = current {
                    if line.isEmpty { current = nil } else { found[label, default: []].append(line) }
                }
            } else if let label = matchedLabel(in: trimmed) {
                current = label
                found[label] = [String(trimmed.dropFirst(label.count + 1)).trimmed]
            } else if let label = current {
                found[label, default: []].append(String(trimmed))
            }
        }
        guard labels.allSatisfy({ found[$0] != nil }) else { return nil }
        func value(_ label: String) -> String? {
            let text = (found[label] ?? []).joined(separator: "\n").trimmed
            let lowered = text.lowercased().trimmingCharacters(in: trailingDotsAndSpaces)
            return text.isEmpty || noneValues.contains(lowered) ? nil : text
        }
        return HydraReportNotes(deviations: value("Deviations"), unfinished: value("Unfinished"), uncertain: value("Uncertain"))
    }

    private static func trimWhitespaceAndBullets(_ raw: Substring) -> Substring {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end, raw[start].isWhitespace {
            raw.formIndex(after: &start)
        }
        while end > start {
            let prev = raw.index(before: end)
            guard raw[prev].isWhitespace else { break }
            end = prev
        }
        while start < end, isBulletOrSpace(raw[start]) {
            raw.formIndex(after: &start)
        }
        while end > start {
            let prev = raw.index(before: end)
            guard isBulletOrSpace(raw[prev]) else { break }
            end = prev
        }
        return raw[start..<end]
    }

    private static func isBulletOrSpace(_ ch: Character) -> Bool {
        ch == "-" || ch == "*" || ch == "•" || ch == " "
    }

    private static func matchedLabel<S: StringProtocol>(in line: S) -> String? {
        guard let first = line.utf8.first else { return nil }
        switch first {
        case UInt8(ascii: "d"), UInt8(ascii: "D"):
            return hasASCIIPrefix(line, "deviations:") ? "Deviations" : nil
        case UInt8(ascii: "u"), UInt8(ascii: "U"):
            if hasASCIIPrefix(line, "unfinished:") { return "Unfinished" }
            if hasASCIIPrefix(line, "uncertain:") { return "Uncertain" }
            return nil
        default:
            return nil
        }
    }

    private static func hasASCIIPrefix<S: StringProtocol>(_ text: S, _ loweredASCIIPrefix: String) -> Bool {
        var iter = text.utf8.makeIterator()
        for expected in loweredASCIIPrefix.utf8 {
            guard let byte = iter.next() else { return false }
            let lowered = (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ? (byte | 0x20) : byte
            if lowered != expected { return false }
        }
        return true
    }
}

/// One head's part in a v2 job, for scoring. Written when the head is sent out and
/// updated as it reports; never rewritten by a later job.
struct HydraJobHeadRecord: Codable, Hashable, Sendable {
    var headID: UUID
    var name: String
    var provider: String?
    var model: String?
    var effort: String?
    var briefChars = 0
    /// The paths the lead's entry said this head owns.
    var files: [String] = []
    var status: HydraHeadInfo.Status = .running
    var seconds: Double?
    var landedFiles = 0
    var conflicts = 0
    var notes: HydraReportNotes?
    /// Whether the report carried the three lines.
    var followedReportFormat: Bool?
    /// How many times the lead sent this head back to rework its part.
    var continuations = 0
}

/// One reviewer the independent review may run. A nil model or effort is the provider's own default.
struct HydraReviewChoice: Codable, Equatable, Sendable {
    var provider: ProviderKind
    var model: String?
    var effort: String?

    /// The providers whose CLIs support headless, read-only one-shot review.
    static let providers: [ProviderKind] = [.codex, .claude, .grok, .pi, .antigravity]
    static let defaultFirst = HydraReviewChoice(provider: .codex, model: nil, effort: "high")
    static let defaultSecond = HydraReviewChoice(provider: .claude, model: nil, effort: "high")

    init(provider: ProviderKind, model: String? = nil, effort: String? = nil) {
        self.provider = provider
        self.model = model
        self.effort = effort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
    }
}

/// One v2 job: a user request in a lead chat and everything Hydra did for it. Appended
/// to `ChatThread.hydraJobs` when the request starts, closed when the job settles.
struct HydraJobRecord: Codable, Hashable, Identifiable, Sendable {
    /// Retained solely for decoding historical stored threads (`ChatThread.hydraJobs`).
    enum MergeOutcome: String, Codable, Sendable {
        case merged
        case failed
        case nothing
    }

    var id = UUID()
    /// The lead turn the user's request started.
    var turnID: UUID?
    var startedAt = Date.now
    var finishedAt: Date?
    /// The user's request, verbatim, as the heads' handoff packet carries it.
    var request = ""
    var leadProvider: String?
    var leadModel: String?
    var leadEffort: String?
    var pairID: UUID?
    var headsProvider: String?
    var headsModel: String?
    var headsEffort: String?
    var headsNote: String?
    /// The delegation tilt the request ran on; nil on records from before it existed.
    var tilt: HydraTilt?
    /// The lead checkout's HEAD when the request started, and whether it had
    /// uncommitted work: the base a replay of this job starts from.
    var baseCommit: String?
    var baseDirty: Bool?
    var rounds = 0
    var heads: [HydraJobHeadRecord] = []
    /// File-editing tool calls the lead made after the first report came back.
    var leadEditsAfterReports = 0
    var leadBuilt = false
    /// The cross-vendor review: who ran it, how many findings, how many the lead took.
    /// `reviewSkipped` says why none ran when one should have.
    var reviewEngine: String?
    var reviewFindings: Int?
    var reviewAccepted: Int?
    var reviewSkipped: String?
    /// A review that came back while the lead was busy: delivered at its next settle.
    var pendingReview: String?
    /// The tree of each checkout the job worked in, keyed by checkout path, taken when the
    /// job started (and when a head first lands in a new checkout): the review diffs
    /// against these, so work that was already there is not shown as the job's.
    var baseTrees: [String: String]?
    /// How the job ended; nil while open, and on records from before this existed.
    var ending: HydraJobEnding?
    /// Historical auto-merge outcome decoded from older stored threads; always nil for new jobs.
    var merge: MergeOutcome?

    var isOpen: Bool { finishedAt == nil }
}

/// What Tivano attaches to every v2 head's brief, outside the lead's own words: the
/// user's request verbatim and who on the team owns what.
struct HydraHandoffPacket: Hashable, Sendable {
    struct Member: Hashable, Sendable {
        var name: String
        var task: String
        var files: [String]
    }

    /// The user's request as they wrote it, capped at `requestLimit` characters.
    var request: String
    /// Paths of the images and files the user attached to that request.
    var attachments: [String] = []
    /// Every head of the block, this one included.
    var team: [Member] = []

    static let requestLimit = 6_000
}

extension HydraJobHeadRecord {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        headID = container.value(.headID, default: UUID())
        name = container.value(.name, default: "")
        provider = container.value(.provider, default: nil)
        model = container.value(.model, default: nil)
        effort = container.value(.effort, default: nil)
        briefChars = container.value(.briefChars, default: 0)
        files = container.value(.files, default: [])
        status = container.value(.status, default: .running)
        seconds = container.value(.seconds, default: nil)
        landedFiles = container.value(.landedFiles, default: 0)
        conflicts = container.value(.conflicts, default: 0)
        notes = container.value(.notes, default: nil)
        followedReportFormat = container.value(.followedReportFormat, default: nil)
        continuations = container.value(.continuations, default: 0)
    }
}

extension HydraJobRecord {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.value(.id, default: UUID())
        turnID = container.value(.turnID, default: nil)
        startedAt = container.value(.startedAt, default: Date.now)
        finishedAt = container.value(.finishedAt, default: nil)
        request = container.value(.request, default: "")
        leadProvider = container.value(.leadProvider, default: nil)
        leadModel = container.value(.leadModel, default: nil)
        leadEffort = container.value(.leadEffort, default: nil)
        pairID = container.value(.pairID, default: nil)
        headsProvider = container.value(.headsProvider, default: nil)
        headsModel = container.value(.headsModel, default: nil)
        headsEffort = container.value(.headsEffort, default: nil)
        headsNote = container.value(.headsNote, default: nil)
        tilt = container.value(.tilt, default: nil)
        baseCommit = container.value(.baseCommit, default: nil)
        baseDirty = container.value(.baseDirty, default: nil)
        rounds = container.value(.rounds, default: 0)
        heads = container.value(.heads, default: [])
        leadEditsAfterReports = container.value(.leadEditsAfterReports, default: 0)
        leadBuilt = container.value(.leadBuilt, default: false)
        reviewEngine = container.value(.reviewEngine, default: nil)
        reviewFindings = container.value(.reviewFindings, default: nil)
        reviewAccepted = container.value(.reviewAccepted, default: nil)
        reviewSkipped = container.value(.reviewSkipped, default: nil)
        pendingReview = container.value(.pendingReview, default: nil)
        baseTrees = container.value(.baseTrees, default: nil)
        ending = container.value(.ending, default: nil)
    }
}
