import Foundation
import Synchronization

/// The one in-memory copy of the resolved MCP servers, published by the store's export
/// after `claude.json` is in place. When the configuration load fails nothing is published
/// and consumers see no servers; that is deliberately fail-closed, with no disk fallback.
enum MCPServerSnapshot {
    private static let state = Mutex<[MCPResolvedServer]?>(nil)

    static func publish(_ servers: [MCPResolvedServer]) {
        state.withLock { $0 = servers }
    }

    static var current: [MCPResolvedServer] {
        state.withLock { $0 ?? [] }
    }

    static func ready() async -> [MCPResolvedServer] {
        await MCPStore.waitUntilReady()
        return current
    }
}
