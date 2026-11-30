import Foundation

struct ThreadCueSnapshot: Equatable, Sendable {
    var cue: ThreadCue?
    var finishedTurnCount: Int
    var lastTurnStatus: TurnStatus?
}

private struct ThreadCueHead: Decodable {
    struct TurnStub: Decodable {
        var id: UUID
        var status: TurnStatus

        enum CodingKeys: String, CodingKey {
            case id, status
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            status = container.value(.status, default: .running)
        }
    }

    var cue: ThreadCue?
    var turnIndex: [ThreadTurnReference]?
    var turns: [TurnStub]?

    enum CodingKeys: String, CodingKey {
        case cue, turnIndex, turns
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cue = container.value(.cue, default: nil)
        turnIndex = try container.decodeIfPresent([ThreadTurnReference].self, forKey: .turnIndex)
        if container.contains(.turns) {
            turns = container.value(.turns, default: [Lenient<TurnStub>]()).compactMap(\.value)
        } else {
            turns = nil
        }
    }
}

extension Storage {
    /// Reads only the thread head file to extract the saved cue and turn summary, skipping
    /// `items` and never touching `.turns/*.json` shards.
    nonisolated static func readThreadCueSnapshot(_ id: UUID) -> ThreadCueSnapshot? {
        DiskWriter.shared.readThreadSynchronously(for: id) {
            guard let data = try? Data(contentsOf: threadURL(id)),
                  let head = try? JSONDecoder.storage.decode(ThreadCueHead.self, from: data) else {
                return nil
            }
            let turns = head.turns ?? []
            let nonRunningCount = turns.count { $0.status != .running }
            let finishedTurnCount: Int
            if let index = head.turnIndex {
                finishedTurnCount = index.count + nonRunningCount
            } else {
                finishedTurnCount = nonRunningCount
            }

            var cue = head.cue
            if let existingCue = cue, let cueTurnID = existingCue.turnID {
                let existsInIndex = head.turnIndex?.contains { $0.id == cueTurnID } ?? false
                let existsInTurns = turns.contains { $0.id == cueTurnID }
                if !existsInIndex && !existsInTurns {
                    cue = nil
                }
            }

            return ThreadCueSnapshot(
                cue: cue,
                finishedTurnCount: finishedTurnCount,
                lastTurnStatus: turns.last?.status
            )
        }
    }
}
