import Foundation

/// Masks credentials and sensitive headers in text and JSON payloads bound for third-party APIs.
enum SecretMask {
    // ICU's \z matches the absolute end of the string, including after a trailing newline.
    private nonisolated static let privateKey = try! NSRegularExpression(
        pattern: #"-----BEGIN [^-]*KEY-----.*?(?:-----END [^-]*KEY-----|\z)"#,
        options: .dotMatchesLineSeparators
    )
    private nonisolated static let token = try! NSRegularExpression(
        pattern: #"\b(?:(?:sk-(?:ant-)?|ghp_|github_pat_|xox[abp]-|AKIA)[A-Za-z0-9_./+=-]+|AIza[0-9A-Za-z_-]{35,})"#
    )
    private nonisolated static let zai = try! NSRegularExpression(
        pattern: #"\b[0-9a-f]{32}\.[A-Za-z0-9]{16}\b"#
    )
    private nonisolated static let bearer = try! NSRegularExpression(
        pattern: #"\bBearer\s+[^\s"',;}]+"#,
        options: .caseInsensitive
    )
    private nonisolated static let googleAPIKeyHeader = try! NSRegularExpression(
        pattern: #"\bx-goog-api-key["']?[ \t]*[:=][ \t]*["']?[^\s"',;}]+"#,
        options: .caseInsensitive
    )
    private nonisolated static let sensitiveJSONAssignment = try! NSRegularExpression(
        pattern: #"("[^"\r\n]*(?:password|passwd|secret|api[_-]?key|apikey|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret|private[_-]?key|authorization|x-api-key|x-goog-api-key)"[ \t]*:[ \t]*)(?:"[^"\r\n]*"|[^\s,}\]]+)"#,
        options: .caseInsensitive
    )
    private nonisolated static let sensitiveKeyValueAssignment = try! NSRegularExpression(
        pattern: #"\b([A-Za-z0-9_.-]*(?:password|passwd|secret|api[_-]?key|apikey|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret|private[_-]?key)\b[ \t]*[:=][ \t]*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s"',;}\])]+)"#,
        options: .caseInsensitive
    )

    private nonisolated static func isSensitiveJSONKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        let fragments = [
            "password", "passwd", "secret", "api_key", "api-key", "apikey",
            "access_token", "access-token", "refresh_token", "refresh-token",
            "auth_token", "auth-token", "private_key", "private-key",
            "authorization", "x-goog-api-key", "x-api-key",
        ]
        return fragments.contains { lower.contains($0) }
    }

    nonisolated static func masked(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let fullReplace = [privateKey, token, zai, bearer, googleAPIKeyHeader]
        var result = fullReplace.reduce(text) { value, expression in
            expression.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..<value.endIndex, in: value),
                withTemplate: "[masked]"
            )
        }
        result = sensitiveJSONAssignment.stringByReplacingMatches(
            in: result,
            range: NSRange(result.startIndex..<result.endIndex, in: result),
            withTemplate: "$1\"[masked]\""
        )
        result = sensitiveKeyValueAssignment.stringByReplacingMatches(
            in: result,
            range: NSRange(result.startIndex..<result.endIndex, in: result),
            withTemplate: "$1[masked]"
        )
        return result
    }

    nonisolated static func masked(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text):
            return .string(masked(text))
        case .array(let values):
            return .array(values.map { masked($0) })
        case .object(let values):
            var result: [String: JSONValue] = [:]
            result.reserveCapacity(values.count)
            for (key, nested) in values {
                let maskedKey = masked(key)
                if isSensitiveJSONKey(key),
                   case .string(let secret) = nested,
                   !secret.trimmed.isEmpty {
                    result[maskedKey] = .string("[masked]")
                } else {
                    result[maskedKey] = masked(nested)
                }
            }
            return .object(result)
        default:
            return value
        }
    }
}
