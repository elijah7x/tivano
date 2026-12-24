import Foundation
import ImageIO

struct TimelineItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var turnID: UUID?
    var date: Date
    var content: Content

    init(id: String = UUID().uuidString, turnID: UUID?, date: Date = .now, content: Content) {
        self.id = id
        self.turnID = turnID
        self.date = date
        self.content = content
    }

    enum Content: Codable, Hashable, Sendable {
        case user(UserMessage)
        case assistant(AssistantMessage)
        case reasoning(ReasoningBlock)
        case tool(ToolCall)
        case plan(ProposedPlan)
        case todos([TodoStep])
        case notice(Notice)
        case turnEnd(TurnSummary)
    }

    /// A thinking block with nothing to read, as a redacted stream leaves behind.
    var isEmptyReasoning: Bool {
        guard case .reasoning(let block) = content else { return false }
        return block.text.trimmed.isEmpty
    }
}

extension TimelineItem {
    /// Model-written prose with its long dashes flattened, for threads stored by a
    /// build that cleaned text only as it arrived. The user's own words, tool output
    /// and notices are not the model's writing and are left exactly as they were.
    var cleanedOfEmDashes: TimelineItem {
        var item = self
        switch item.content {
        case .assistant(var message):
            message.text = TextCleanup.withoutEmDashes(message.text)
            item.content = .assistant(message)
        case .reasoning(var block):
            block.text = TextCleanup.withoutEmDashes(block.text)
            item.content = .reasoning(block)
        case .plan(var plan):
            plan.markdown = TextCleanup.withoutEmDashes(plan.markdown)
            item.content = .plan(plan)
        default:
            break
        }
        return item
    }
}

/// Provider raw value and model id captured when a sub-agent reports back, so archived
/// heads and reused roster slots keep the exact model that produced the report.
struct HydraHeadModelSnapshot: Codable, Hashable, Sendable {
    var provider: String
    var model: String?
}

struct UserMessage: Codable, Hashable, Sendable {
    var text: String
    var attachments: [Attachment] = []
    /// Set when the message is Hydra's rather than the user's own words: the roster
    /// places of the heads reporting back, or empty for a note from Hydra itself.
    var hydraHeads: [Int]?
    /// Model snapshot per reporting head's roster name, captured when the report is written.
    /// Optional, so threads stored before it still decode.
    var hydraHeadModels: [String: HydraHeadModelSnapshot]? = nil
    /// Thread id per reporting head's roster name, captured when the report is written so
    /// archived heads and reused roster slots keep pointing to the original thread.
    var hydraHeadIDs: [String: UUID]? = nil
    /// Set when the message is the lead's brief to a head, shown as a pill rather
    /// than a plain bubble. Optional, so threads stored before it still decode.
    var hydraBrief: Bool?

    var isFromHydra: Bool { hydraHeads != nil }
    var isHydraBrief: Bool { hydraBrief == true }
}

/// One queued follow-up prompt. Sent as a direct user chat message once the
/// running turn finishes, so the user can steer the chat while it works and
/// stack several follow-ups that run one after another.
struct FollowUpPrompt: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var text: String
    var attachments: [Attachment] = []
    var createdAt = Date.now
    /// Prompts sharing a bundle sit together, show one number and go out as one
    /// message (see `ThreadRuntime.bundleFollowUp`).
    var bundleID: UUID? = nil
    /// True for a turn Tivano started on its own (an auto-continuation, a report) that lost
    /// the race to start and was queued: it keeps that provenance, so draining it does not
    /// pass for the user's own message. Optional so queues saved before it decode.
    var automatic: Bool? = nil

    var isEmpty: Bool {
        attachments.isEmpty && !text.contains { !$0.isWhitespace }
    }
}

struct Attachment: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var path: String
    var mimeType: String

    var url: URL { URL(fileURLWithPath: path) }
    var isImage: Bool { mimeType.hasPrefix("image/") }

    /// The images among the attachments with their bytes as base64, read and encoded off
    /// the main actor: a photo is megabytes, and its string a third larger again. A photo
    /// past `maxPixelSize` on its longest side is downscaled to a JPEG here, once, so
    /// every provider and every token count gets the smaller copy.
    @concurrent
    static func base64Images(_ attachments: [Attachment]) async -> [(image: Attachment, base64: String)] {
        attachments.compactMap { attachment in
            guard attachment.isImage, let data = try? Data(contentsOf: attachment.url) else { return nil }
            let downscaled = downscaledJPEG(data)
            var sent = attachment
            if downscaled != nil { sent.mimeType = "image/jpeg" }
            return (sent, (downscaled ?? data).base64EncodedString())
        }
    }

    /// The longest side a photo may keep on its way to a provider.
    private static let maxPixelSize = 2000

    /// A JPEG of the image at no more than `maxPixelSize` on its longest side, or nil for
    /// an image already that small or one ImageIO cannot read, which keeps its own bytes.
    /// The thumbnail is generated with its transform applied, so an orientation flag does
    /// not reach the provider as a sideways photo.
    private static func downscaledJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) > maxPixelSize else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let output = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

struct AssistantMessage: Codable, Hashable, Sendable {
    var text: String
    var isStreaming = false
}

struct ReasoningBlock: Codable, Hashable, Sendable {
    var text: String
    var isStreaming = false
}

struct ToolCall: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case command
        case read
        case edit
        case search
        case web
        case mcp
        case agent
        case other
    }

    enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case declined
    }

    static let outputLimit = 60_000

    var kind: Kind
    var title: String
    var detail: String?
    var output = ""
    var status: Status = .running
    var exitCode: Int?
    var edits: [FileEdit] = []
    /// Pictures the tool made or returned, kept in app storage. Nil on rows recorded before.
    var images: [Attachment]?
    /// Whether those pictures are a result the agent sent or generated, not a step's
    /// screenshot. Nil on rows recorded before the provider said which.
    var deliversImages: Bool?
    var startedAt = Date.now
    var finishedAt: Date?

    mutating func appendOutput(_ text: String) {
        output += text
        trimOutput()
    }

    mutating func setOutput(_ text: String) {
        output = text
        trimOutput()
    }

    mutating func finish(_ status: Status) {
        self.status = status
        if finishedAt == nil { finishedAt = .now }
    }

    private mutating func trimOutput() {
        guard output.utf8.count > Self.outputLimit else { return }
        let half = Self.outputLimit / 2
        // Pure ASCII without CR guarantees 1 UTF-8 byte == 1 Character (no CRLF or multi-byte
        // grapheme clusters), so slicing by UTF-8 offset avoids walking 30k grapheme clusters.
        let isPureASCIITail = output.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            let start = buffer.count - half
            guard start > 0 else { return false }
            for index in (start - 1)..<buffer.count {
                let byte = buffer[index]
                if byte >= 128 || byte == 13 { return false }
            }
            return true
        } ?? false
        if isPureASCIITail {
            let start = output.utf8.index(output.utf8.endIndex, offsetBy: -half)
            var trimmed = String()
            trimmed.reserveCapacity(3 + half)
            trimmed.append("…")
            trimmed.append(contentsOf: output[start...])
            output = trimmed
            return
        }
        output = "…" + String(output.suffix(half))
    }
}

struct FileEdit: Codable, Hashable, Sendable {
    var path: String
    var diff: String?
    var additions = 0
    var deletions = 0
}

struct ProposedPlan: Codable, Hashable, Sendable {
    enum State: String, Codable, Sendable {
        case drafting
        case proposed
        case accepted
        case dismissed
    }

    var markdown: String
    var state: State
}

struct TodoStep: Codable, Hashable, Sendable {
    enum Status: String, Codable, Sendable {
        case pending
        case active
        case done
    }

    var text: String
    var status: Status
}

struct Notice: Codable, Hashable, Sendable {
    enum Level: String, Codable, Sendable {
        case info
        case warning
        case error
    }

    var level: Level
    var message: String
    /// Set on usage-limit notices written by earlier versions. Kept so their saved
    /// timelines still decode; nothing new sets it.
    var limit: LimitNotice? = nil
}

/// The chat an earlier version's usage-limit notice belonged to.
struct LimitNotice: Codable, Hashable, Sendable {
    var threadID: UUID
}

enum TurnStatus: String, Codable, Sendable {
    case running
    case completed
    case interrupted
    case failed
}

struct TurnSummary: Codable, Hashable, Sendable {
    var turnID: UUID
    var status: TurnStatus
    var duration: TimeInterval
    var filesChanged: Int
    var additions: Int
    var deletions: Int
    var changes: FileChangeSummary?
}

/// One outcome of the Hydra auto-merge for this thread, kept so the lead can be told the true merge state at the front of its next message.
struct HydraMergeRecord: Codable, Hashable, Sendable {
    /// `held` is no longer written: a merge never waits on another chat's files now. It
    /// stays so records written by earlier versions still decode.
    enum Outcome: String, Codable, Sendable { case merged, failed, stray, held, settled }
    var at: Date
    var outcome: Outcome
    var project: String?
    var label: String?
    var url: URL?
    var files: Int
    var detail: String?
    /// A failure that clears by itself and is retried quietly (the forge still checking,
    /// a remote that moved); nil on the ones that need the user.
    var retryable: Bool? = nil
}

struct TurnRecord: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var index: Int
    var providerTurnID: String?
    var startedAt = Date.now
    var completedAt: Date?
    var status: TurnStatus = .running
    var baseCheckpoint: String?
    var endCheckpoint: String?
    var userItemID: String?
    /// The provider's own diff, used when the workspace is not a git repository.
    var providerDiff: String?
    /// The provider's last message id in this turn, used to rewind a conversation.
    var providerAnchor: String?
    /// Repository-relative paths this turn's agent edited, so changes made elsewhere in the
    /// repository during the turn are never attributed to the thread. Nil on turns recorded before.
    var touchedPaths: [String]?
    /// What the providers' ledgers counted on this turn, one report per provider, model and
    /// head, so a run's spend is attributable after the app has moved on. Nil on turns
    /// recorded before, and on those no ledger reported for.
    var tokenSpends: [TokenSpend]?
    /// This turn's work has landed on the branch: the auto-merge took it, and the next one
    /// starts from what came after it.
    var hydraMerged = false
    /// Compact-reply reminder (`on` / `off`) committed when this turn was sent, if any.
    var compactReplyReminder: String? = nil
    /// Thread `compactReplyTranscriptOverride` immediately before this turn committed its reminder.
    var compactReplyPreviousOverride: String? = nil
    /// Provider session ID active when this turn committed its compact-reply reminder.
    var compactReplyReminderSessionID: String? = nil
}

extension TurnRecord {
    /// Read field by field, so a turn stored by an earlier build, which knew nothing of
    /// the newest of them, still reads as the turn it was rather than being dropped.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.value(.id, default: UUID())
        index = container.value(.index, default: 0)
        providerTurnID = container.value(.providerTurnID, default: nil)
        startedAt = container.value(.startedAt, default: Date.now)
        completedAt = container.value(.completedAt, default: nil)
        status = container.value(.status, default: .running)
        baseCheckpoint = container.value(.baseCheckpoint, default: nil)
        endCheckpoint = container.value(.endCheckpoint, default: nil)
        userItemID = container.value(.userItemID, default: nil)
        providerDiff = container.value(.providerDiff, default: nil)
        providerAnchor = container.value(.providerAnchor, default: nil)
        touchedPaths = container.value(.touchedPaths, default: nil)
        tokenSpends = container.value(.tokenSpends, default: nil)
        hydraMerged = container.value(.hydraMerged, default: false)
        compactReplyReminder = container.value(.compactReplyReminder, default: nil)
        compactReplyPreviousOverride = container.value(.compactReplyPreviousOverride, default: nil)
        compactReplyReminderSessionID = container.value(.compactReplyReminderSessionID, default: nil)
    }
}

struct ContextUsage: Codable, Hashable, Sendable {
    var usedTokens: Int
    var windowTokens: Int?

    var fraction: Double? {
        guard let windowTokens, windowTokens > 0 else { return nil }
        return Double(usedTokens) / Double(windowTokens)
    }

    /// A fraction as a whole percentage. A provider's numbers can put it past what an
    /// `Int` holds, and converting that directly would quit the app.
    static func percent(_ fraction: Double, rounded: Bool = false) -> Int {
        guard !fraction.isNaN else { return 0 }
        let percent = min(max(fraction * 100, 0), 1_000_000)
        return Int(rounded ? percent.rounded() : percent)
    }
}

struct ThreadTurnReference: Codable, Equatable, Sendable {
    var id: UUID
    var revision: UInt64
    /// True for a turn a load could neither read nor copy aside (`ThreadRuntime.keepUnreadTurns`).
    /// It stays listed, so no save prunes its file, but a recent read skips it
    /// (`Storage.readRecentDocument`): it neither counts toward the newest turns nor fails
    /// their read, and loads with the older turns. Nil on every other turn, and then not written.
    var unread: Bool? = nil
}

struct ThreadCue: Codable, Equatable, Sendable {
    var goal: String
    var stage: String
    var turnID: UUID?
    var turnCount: Int
    var updatedAt: Date
}

struct ThreadDocument: Codable, Equatable, Sendable {
    var threadID: UUID
    /// Nil identifies the legacy, self-contained document format.
    var turnIndex: [ThreadTurnReference]? = nil
    var itemPositions: [String: Double]? = nil
    var items: [TimelineItem] = []
    var turns: [TurnRecord] = []
    var usage: ContextUsage?
    var followUps: [FollowUpPrompt] = []
    var hydraMerges: [HydraMergeRecord] = []
    /// The forwarded chat this thread continues, when the user opened it with one. Nil for
    /// a thread that started here. Optional, so threads stored before it still decode.
    var continuation: ThreadContinuation? = nil
    /// The forwarded chat a provider switch's snapshot folded in, restored once the snapshot is sent or dropped.
    var forwardedContinuation: ThreadContinuation? = nil
    var cue: ThreadCue? = nil

    init(threadID: UUID) {
        self.threadID = threadID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        threadID = try container.decode(UUID.self, forKey: .threadID)
        turnIndex = try container.decodeIfPresent([ThreadTurnReference].self, forKey: .turnIndex)
        itemPositions = try container.decodeIfPresent([String: Double].self, forKey: .itemPositions)
        items = container.value(.items, default: [Lenient<TimelineItem>]()).compactMap(\.value)
        turns = container.value(.turns, default: [Lenient<TurnRecord>]()).compactMap(\.value)
        usage = container.value(.usage, default: nil)
        followUps = container.value(.followUps, default: [Lenient<FollowUpPrompt>]()).compactMap(\.value)
        hydraMerges = container.value(.hydraMerges, default: [Lenient<HydraMergeRecord>]()).compactMap(\.value)
        continuation = container.value(.continuation, default: nil)
        forwardedContinuation = container.value(.forwardedContinuation, default: nil)
        cue = container.value(.cue, default: nil)
    }
}
