import Foundation

// Throughput of an agent's stdout through `StdioProcess.messages`: `/bin/cat` replays a
// fixture of newline-framed JSON-RPC notifications, and every frame is read to the end.
// The same harness is compiled against two versions of the stream sources, so the only
// difference between the binaries is the code that frames, parses and accounts for output.
@main
struct StdioStreamBench {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 2 else {
            FileHandle.standardError.write(Data("usage: stdio-stream-bench <fixture.jsonl>\n".utf8))
            exit(2)
        }
        let fixture = URL(fileURLWithPath: arguments[1])
        let process = StdioProcess(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [fixture.path],
            directory: fixture.deletingLastPathComponent(),
            environment: [:]
        )
        let start = DispatchTime.now().uptimeNanoseconds
        try process.start()
        var frames = 0
        var notifications = 0
        for await message in process.messages {
            frames += 1
            // Touch the decoded value, as a session does, so the parse cannot be skipped.
            if case .object(let object) = message, object["method"] != nil { notifications += 1 }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        guard frames > 0, notifications == frames else {
            FileHandle.standardError.write(Data("read \(frames) frames, \(notifications) notifications\n".utf8))
            exit(1)
        }
        print("{\"frames\": \(frames), \"nanoseconds\": \(elapsed)}")
    }
}
