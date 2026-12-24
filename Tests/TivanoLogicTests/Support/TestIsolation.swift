import Foundation

/// Creates a unique, isolated temporary directory for a single test and removes it on deinit
/// or explicit cleanup. Logic tests must never read or write the user's real Application Support,
/// Keychain, or UserDefaults.standard state.
final class IsolatedTempDirectory: Sendable {
    let url: URL

    init(prefix: String = "tivano-logic-test", parent: URL? = nil) throws {
        let base = parent ?? FileManager.default.temporaryDirectory
        let name = "\(prefix)-\(UUID().uuidString.lowercased())"
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir
    }

    func child(_ relativePath: String) -> URL {
        url.appendingPathComponent(relativePath)
    }

    func writeFile(_ relativePath: String, content: String) throws -> URL {
        let target = child(relativePath)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: target, atomically: true, encoding: .utf8)
        return target
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Read-only access to repository source files for structural wiring invariants that cannot
/// yet be expressed purely via Swift types (for example, checking private actor internals).
enum RepositorySource {
    static let root: URL = {
        // Tests/TivanoLogicTests/Support/TestIsolation.swift -> repo root is 4 levels up.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Support
            .deletingLastPathComponent() // TivanoLogicTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }()

    static func read(_ relativePath: String) throws -> String {
        let url = root.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Extracts a single braced block starting at `marker` while skipping comments and strings.
    static func extractBracedBlock(in source: String, marker: String) -> String? {
        guard let markerRange = source.range(of: marker) else { return nil }
        // Require uniqueness so refactored/duplicated markers fail loudly.
        if source[markerRange.upperBound...].range(of: marker) != nil {
            return nil
        }
        let chars = Array(source)
        let startOffset = source.distance(from: source.startIndex, to: markerRange.lowerBound)
        let searchFrom = source.distance(from: source.startIndex, to: markerRange.upperBound)
        var openIdx: Int?
        for i in searchFrom..<chars.count {
            if chars[i] == "{" {
                openIdx = i
                break
            }
        }
        guard let opening = openIdx else { return nil }

        var depth = 0
        var inString = false
        var inLineComment = false
        var blockCommentDepth = 0
        var i = opening
        while i < chars.count {
            let ch = chars[i]
            let nxt: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            if inLineComment {
                if ch == "\n" { inLineComment = false }
                i += 1
                continue
            }
            if blockCommentDepth > 0 {
                if ch == "/" && nxt == "*" {
                    blockCommentDepth += 1
                    i += 2
                    continue
                }
                if ch == "*" && nxt == "/" {
                    blockCommentDepth -= 1
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if inString {
                if ch == "\\" {
                    i += 2
                    continue
                }
                if ch == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if ch == "/" && nxt == "/" {
                inLineComment = true
                i += 2
                continue
            }
            if ch == "/" && nxt == "*" {
                blockCommentDepth = 1
                i += 2
                continue
            }
            if ch == "\"" {
                inString = true
                i += 1
                continue
            }
            if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return String(chars[startOffset...i])
                }
            }
            i += 1
        }
        return nil
    }
}
