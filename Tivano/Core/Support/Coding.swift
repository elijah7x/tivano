import Foundation

extension KeyedDecodingContainer {
    /// Decodes a value that older saves may not contain.
    func value<T: Decodable>(_ key: Key, default fallback: @autoclosure () -> T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback()
    }
}

/// Decodes an element without failing the surrounding collection.
struct Lenient<Element: Decodable>: Decodable {
    var value: Element?

    init(from decoder: Decoder) throws {
        value = try? Element(from: decoder)
    }
}

extension JSONEncoder {
    static let storage: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let storagePretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let storage: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Shared retired API-key provider model migration helper kept in `Core/Support` so
/// standalone persistence checks can compile `Library.swift` and `TokenSpend.swift`
/// without pulling in the full `Provider.swift` catalog.
enum RetiredTivanoCodeMigration {
    static let defaults: [String: String] = [
        "deepseek": "deepseek-v4-pro",
        "meta": "muse-spark-1.3",
        "zai": "glm-5.3",
    ]

    static func migratedModel(_ model: String?, fromRawProvider raw: String?, fillDefault: Bool) -> String? {
        guard let raw, let defaultModel = defaults[raw] else { return model }
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return fillDefault ? "\(raw)/\(defaultModel)" : nil
        }
        let prefix = "\(raw)/"
        return trimmed.hasPrefix(prefix) ? trimmed : "\(prefix)\(trimmed)"
    }
}
