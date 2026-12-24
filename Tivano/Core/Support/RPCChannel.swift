import Foundation

/// The far end of a line-framed JSON RPC session: what `PiRPCSession` needs from the
/// process it talks to.
///
/// A `StdioProcess` is one (one child process per session, as Pi and omp run); a channel
/// multiplexed over a shared process (the Tivano Code runtime) is another. `messages` is
/// an associated type rather than one erased stream, so `StdioProcess` hands over its own
/// `MessageStream` untouched: its frames stay counted against the process's output
/// backlog until the session reads them, as before.
protocol RPCChannel: AnyObject, Sendable {
    associatedtype Messages: AsyncSequence<JSONValue, Never>, Sendable

    /// Every message the peer sends, in order; finishes when the channel closes.
    var messages: Messages { get }
    var isRunning: Bool { get }
    /// The last few kilobytes of the peer's diagnostics, for an error message.
    var errorTail: String { get }

    /// Sends one message, framed for the peer.
    func send(_ message: JSONValue, completion: ((Bool) -> Void)?)
    /// Writes one already-encoded message (a JSON object and its line feed).
    func write(_ data: Data, completion: ((Bool) -> Void)?)
    /// Closes the channel; `messages` finishes and `waitForExit` returns.
    func terminate()
    /// The exit status once the channel is closed.
    func waitForExit() async -> Int32
}

extension StdioProcess: RPCChannel {}
