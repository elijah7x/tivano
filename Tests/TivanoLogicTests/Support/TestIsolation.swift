import Foundation

/// Creates a unique, isolated temporary directory for a single test and removes it on deinit
/// or explicit cleanup. Logic tests must never read or write the user's real Application Support,
/// Keychain, or UserDefaults.standard state.
final class IsolatedTempDirectory: Sendable {
    let url: URL

    init(prefix: String = "tivano-logic-test") throws {
        let base = FileManager.default.temporaryDirectory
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
