import Foundation

// Throughput of an agent's stdout through `StdioProcess.messages`: `/bin/cat` replays a
// fixture of newline-framed JSON-RPC notifications, and every frame is read to the end.
// The same harness is compiled against two versions of the stream sources, so the only
// difference between the binaries is the code that frames, parses and accounts for output.
@main
struct StdioStreamBench {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            FileHandle.standardError.write(
                Data("usage: stdio-stream-bench <fixture.jsonl> [--slow-us <microseconds>] [--coalesce]\n".utf8)
            )
            exit(2)
        }
        let fixture = URL(fileURLWithPath: arguments[1])
        var slowUs = 0
        var useCoalescing = false
        var index = 2
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--slow-us", index + 1 < arguments.count, let parsed = Int(arguments[index + 1]), parsed >= 0 {
                slowUs = parsed
                index += 2
            } else if arg == "--coalesce" {
                useCoalescing = true
                index += 1
            } else {
                FileHandle.standardError.write(Data("unknown argument: \(arg)\n".utf8))
                exit(2)
            }
        }

        #if HAS_STREAM_COALESCING
        let coalescingActive = useCoalescing
        let process = StdioProcess(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [fixture.path],
            directory: fixture.deletingLastPathComponent(),
            environment: [:],
            coalescing: useCoalescing ? .acpSessionUpdate : nil
        )
        #else
        let coalescingActive = false
        let process = StdioProcess(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [fixture.path],
            directory: fixture.deletingLastPathComponent(),
            environment: [:]
        )
        #endif

        let slowNs = UInt64(slowUs) * 1_000
        let start = DispatchTime.now().uptimeNanoseconds
        try process.start()
        var frames = 0
        var notifications = 0
        var textBytes = 0
        var barriers = 0
        var consumerNanoseconds: UInt64 = 0
        var workSink: UInt64 = 0

        for await message in process.messages {
            frames += 1
            // Touch the decoded value, as a session does, so the parse cannot be skipped.
            if case .object(let object) = message, object["method"] != nil {
                notifications += 1
                if slowNs > 0, let update = object["params"]?["update"] {
                    let kind = update["sessionUpdate"]?.string
                    if kind == "agent_message_chunk" {
                        textBytes += update["content"]?["text"]?.string?.utf8.count ?? 0
                    } else if kind == "tool_call_update" {
                        barriers += 1
                    }
                }
            }
            if slowNs > 0 {
                let workStart = DispatchTime.now().uptimeNanoseconds
                let deadline = workStart &+ slowNs
                var spin = UInt64(frames)
                while DispatchTime.now().uptimeNanoseconds < deadline {
                    spin = spin &* 6364136223846793005 &+ 1
                }
                workSink ^= spin
                consumerNanoseconds &+= DispatchTime.now().uptimeNanoseconds - workStart
            }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        guard frames > 0, notifications == frames else {
            FileHandle.standardError.write(Data("read \(frames) frames, \(notifications) notifications\n".utf8))
            exit(1)
        }
        if slowNs > 0 {
            if workSink == UInt64.max {
                FileHandle.standardError.write(Data())
            }
            let coalescingJSON = coalescingActive ? "true" : "false"
            print(
                "{\"frames\": \(frames), \"nanoseconds\": \(elapsed), "
                    + "\"consumer_nanoseconds\": \(consumerNanoseconds), "
                    + "\"text_bytes\": \(textBytes), \"barriers\": \(barriers), "
                    + "\"coalescing\": \(coalescingJSON)}"
            )
        } else {
            print("{\"frames\": \(frames), \"nanoseconds\": \(elapsed)}")
        }
    }
}
