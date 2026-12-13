import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() {
        throw CheckFailure(message: message())
    }
}

func waitUntil(timeout: Duration, _ predicate: @escaping @Sendable () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return predicate()
}

func finishProcess(_ process: StdioProcess) async {
    await process.terminateAndWait(timeout: 5)
    if !process.isFinished {
        process.killNow()
    }
}

func writeJSONLines(_ values: [JSONValue], to url: URL) throws -> Int {
    var output = Data()
    var rawBytes = 0
    for value in values {
        let encoded = value.data()
        rawBytes += encoded.count
        output.append(encoded)
        output.append(0x0A)
    }
    try output.write(to: url)
    return rawBytes
}

func acpChunk(
    sessionID: String = "sess-1",
    kind: String = "agent_message_chunk",
    text: String,
    contentType: String = "text",
    messageID: String? = nil,
    extraTop: [String: JSONValue] = [:],
    extraParams: [String: JSONValue] = [:],
    extraUpdate: [String: JSONValue] = [:],
    extraContent: [String: JSONValue] = [:],
    includeJSONRPC: Bool = true
) -> JSONValue {
    var content: [String: JSONValue] = ["type": .string(contentType), "text": .string(text)]
    for (k, v) in extraContent { content[k] = v }
    var update: [String: JSONValue] = ["sessionUpdate": .string(kind), "content": .object(content)]
    if let messageID { update["messageId"] = .string(messageID) }
    for (k, v) in extraUpdate { update[k] = v }
    var params: [String: JSONValue] = ["sessionId": .string(sessionID), "update": .object(update)]
    for (k, v) in extraParams { params[k] = v }
    var top: [String: JSONValue] = ["method": "session/update", "params": .object(params)]
    if includeJSONRPC { top["jsonrpc"] = "2.0" }
    for (k, v) in extraTop { top[k] = v }
    return .object(top)
}

func acpToolCallBarrier(sessionID: String = "sess-1", toolID: String) -> JSONValue {
    [
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": [
            "sessionId": .string(sessionID),
            "update": [
                "sessionUpdate": "tool_call",
                "toolCallId": .string(toolID),
                "title": "Run",
            ],
        ],
    ]
}

func codexDelta(
    method: String,
    threadID: String? = "thr-1",
    turnID: String? = "turn-1",
    itemID: String = "item-1",
    delta: String,
    extraParams: [String: JSONValue] = [:],
    extraTop: [String: JSONValue] = [:]
) -> JSONValue {
    var params: [String: JSONValue] = ["itemId": .string(itemID), "delta": .string(delta)]
    if let threadID { params["threadId"] = .string(threadID) }
    if let turnID { params["turnId"] = .string(turnID) }
    for (k, v) in extraParams { params[k] = v }
    var top: [String: JSONValue] = ["method": .string(method), "params": .object(params)]
    for (k, v) in extraTop { top[k] = v }
    return .object(top)
}

func claudeDelta(
    sessionID: JSONValue? = .string("csess-1"),
    parentToolUseID: JSONValue? = .null,
    index: Int = 0,
    deltaType: String = "text_delta",
    field: String = "text",
    text: String,
    uuid: String? = nil
) -> JSONValue {
    var top: [String: JSONValue] = [
        "type": "stream_event",
        "event": [
            "type": "content_block_delta",
            "index": .int(index),
            "delta": [
                "type": .string(deltaType),
                field: .string(text),
            ],
        ],
    ]
    if let sessionID { top["session_id"] = sessionID }
    if let parentToolUseID { top["parent_tool_use_id"] = parentToolUseID }
    if let uuid { top["uuid"] = .string(uuid) }
    return .object(top)
}

@main
struct CoalescingHarness {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 5 else {
            fputs("FAIL: usage: coalescing-harness <scenario> <workDir> <pythonPath> <peerPath>\n", stderr)
            exit(2)
        }
        let scenario = args[1]
        let workURL = URL(fileURLWithPath: args[2], isDirectory: true)
        let pythonURL = URL(fileURLWithPath: args[3])
        let peerPath = args[4]
        let env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": workURL.path,
            "TMPDIR": workURL.path + "/",
            "PYTHONDONTWRITEBYTECODE": "1",
        ]

        do {
            switch scenario {
            case "rule-keys":
                try runRuleKeyCases()
            case "no-merge-while-draining":
                try await runNoMergeWhileDraining(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "merges-while-blocked":
                try await runMergesWhileBlocked(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "barriers-order-taken":
                try await runBarriersOrderAndTaken(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "one-mb-split":
                try await runOneMBSplit(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "messages-and-batch":
                try await runMessagesAndBatch(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "backlog-limit-fails":
                try await runBacklogLimitFails(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "eof-drains-then-finishes":
                try await runEOFDrainsThenFinishes(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "cancellation-releases-holds":
                try await runCancellationReleasesHolds(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            case "main-actor-isolation":
                try await runMainActorIsolation(workURL: workURL, pythonURL: pythonURL, peerPath: peerPath, env: env)
            default:
                throw CheckFailure(message: "unknown scenario: \(scenario)")
            }
            print("PASS \(scenario)")
        } catch {
            fputs("FAIL [\(scenario)]: \(error)\n", stderr)
            exit(1)
        }
    }

    // MARK: - 1. Positive and negative key/merge cases for all three rules

    static func runRuleKeyCases() throws {
        // --- ACP ---
        let acp = StreamCoalescing.acpSessionUpdate
        let acpMsg1 = acpChunk(sessionID: "s1", kind: "agent_message_chunk", text: "Hello ")
        let acpMsg2 = acpChunk(sessionID: "s1", kind: "agent_message_chunk", text: "world")
        try require(acp.key(acpMsg1) != nil && acp.key(acpMsg1) == acp.key(acpMsg2), "acp: matching message chunks must share key")
        let acpMerged = acp.merge(acpMsg1, acpMsg2)
        try require(acpMerged?["params"]?["update"]?["content"]?["text"]?.string == "Hello world", "acp: merge must concatenate content.text")

        let acpThought1 = acpChunk(sessionID: "s1", kind: "agent_thought_chunk", text: "Think ")
        let acpThought2 = acpChunk(sessionID: "s1", kind: "agent_thought_chunk", text: "more")
        try require(acp.key(acpThought1) != nil && acp.key(acpThought1) == acp.key(acpThought2), "acp: matching thought chunks must share key")
        try require(acp.key(acpMsg1) != acp.key(acpThought1), "acp: message and thought chunks must not share key")
        try require(acp.merge(acpMsg1, acpThought1) == nil, "acp: message and thought chunks must not merge")
        try require(acp.merge(acpThought1, acpThought2)?["params"]?["update"]?["content"]?["text"]?.string == "Think more", "acp: thought merge mismatch")

        let acpSameMsgID1 = acpChunk(sessionID: "s1", text: "A", messageID: "m1")
        let acpSameMsgID2 = acpChunk(sessionID: "s1", text: "B", messageID: "m1")
        try require(acp.key(acpSameMsgID1) != nil && acp.key(acpSameMsgID1) == acp.key(acpSameMsgID2), "acp: matching messageId must share key")
        let acpMsgIDMerged = acp.merge(acpSameMsgID1, acpSameMsgID2)
        try require(acpMsgIDMerged?["params"]?["update"]?["content"]?["text"]?.string == "AB", "acp: matching messageId must merge")
        try require(acpMsgIDMerged?["params"]?["update"]?["messageId"]?.string == "m1", "acp: merged messageId must be preserved")

        // ACP negative cases
        let acpOtherSession = acpChunk(sessionID: "s2", text: "world")
        try require(acp.key(acpMsg1) != acp.key(acpOtherSession), "acp: different sessionId must not match")
        try require(acp.merge(acpMsg1, acpOtherSession) == nil, "acp: different sessionId must not merge")

        let acpDiffMsgID = acpChunk(sessionID: "s1", text: "B", messageID: "m2")
        try require(acp.key(acpSameMsgID1) != acp.key(acpDiffMsgID), "acp: different messageId must not match")
        try require(acp.merge(acpSameMsgID1, acpDiffMsgID) == nil, "acp: different messageId must not merge")
        try require(acp.key(acpMsg1) != acp.key(acpSameMsgID1), "acp: present vs absent messageId must not match")
        try require(acp.merge(acpMsg1, acpSameMsgID1) == nil, "acp: present vs absent messageId must not merge")

        let acpExtraContent = acpChunk(sessionID: "s1", text: "B", extraContent: ["annotations": ["audience": ["user"]]])
        try require(acp.key(acpMsg1) != acp.key(acpExtraContent), "acp: differing content sibling field must not match")
        try require(acp.merge(acpMsg1, acpExtraContent) == nil, "acp: differing content sibling field must not merge")

        let acpExtraUpdate = acpChunk(sessionID: "s1", text: "B", extraUpdate: ["_meta": ["seq": 2]])
        try require(acp.key(acpMsg1) != acp.key(acpExtraUpdate), "acp: differing update sibling field must not match")
        try require(acp.merge(acpMsg1, acpExtraUpdate) == nil, "acp: differing update sibling field must not merge")

        let acpExtraParams = acpChunk(sessionID: "s1", text: "B", extraParams: ["_meta": ["k": "v"]])
        try require(acp.key(acpMsg1) != acp.key(acpExtraParams), "acp: differing params sibling field must not match")
        try require(acp.merge(acpMsg1, acpExtraParams) == nil, "acp: differing params sibling field must not merge")

        let acpNoJSONRPC = acpChunk(sessionID: "s1", text: "B", includeJSONRPC: false)
        try require(acp.key(acpMsg1) != acp.key(acpNoJSONRPC), "acp: differing top-level jsonrpc must not match")
        try require(acp.merge(acpMsg1, acpNoJSONRPC) == nil, "acp: differing top-level jsonrpc must not merge")

        let acpImage = acpChunk(sessionID: "s1", text: "img", contentType: "image")
        try require(acp.key(acpImage) == nil, "acp: image content must not coalesce")
        let acpRequest = acpChunk(sessionID: "s1", text: "req", extraTop: ["id": 1])
        try require(acp.key(acpRequest) == nil, "acp: JSON-RPC request with id must not coalesce")
        let acpBarrier = acpToolCallBarrier(toolID: "t1")
        try require(acp.key(acpBarrier) == nil, "acp: tool_call must not coalesce")
        let acpOtherMethod: JSONValue = ["jsonrpc": "2.0", "method": "session/other", "params": ["sessionId": "s1"]]
        try require(acp.key(acpOtherMethod) == nil, "acp: non-session/update method must not coalesce")

        // --- Codex ---
        let codex = StreamCoalescing.codexAppServer
        let codexMethods = [
            "item/agentMessage/delta",
            "item/reasoning/summaryTextDelta",
            "item/reasoning/textDelta",
            "item/commandExecution/outputDelta",
            "item/plan/delta",
        ]
        for method in codexMethods {
            let a = codexDelta(method: method, delta: "part1-", extraParams: method.contains("reasoning") ? ["summaryIndex": 0] : [:])
            let b = codexDelta(method: method, delta: "part2", extraParams: method.contains("reasoning") ? ["summaryIndex": 0] : [:])
            try require(codex.key(a) != nil && codex.key(a) == codex.key(b), "codex: \(method) matching frames must share key")
            let merged = codex.merge(a, b)
            try require(merged?["params"]?["delta"]?.string == "part1-part2", "codex: \(method) merge must concatenate delta")
        }

        // Codex negative cases
        let cMsg = codexDelta(method: "item/agentMessage/delta", delta: "a")
        let cPlan = codexDelta(method: "item/plan/delta", delta: "b")
        try require(codex.key(cMsg) != codex.key(cPlan), "codex: different methods must not match")
        try require(codex.merge(cMsg, cPlan) == nil, "codex: different methods must not merge")

        let cDiffThread = codexDelta(method: "item/agentMessage/delta", threadID: "thr-2", delta: "b")
        try require(codex.key(cMsg) != codex.key(cDiffThread), "codex: different threadId must not match")
        try require(codex.merge(cMsg, cDiffThread) == nil, "codex: different threadId must not merge")

        let cDiffTurn = codexDelta(method: "item/agentMessage/delta", turnID: "turn-2", delta: "b")
        try require(codex.key(cMsg) != codex.key(cDiffTurn), "codex: different turnId must not match")
        try require(codex.merge(cMsg, cDiffTurn) == nil, "codex: different turnId must not merge")

        let cDiffItem = codexDelta(method: "item/agentMessage/delta", itemID: "item-2", delta: "b")
        try require(codex.key(cMsg) != codex.key(cDiffItem), "codex: different itemId must not match")
        try require(codex.merge(cMsg, cDiffItem) == nil, "codex: different itemId must not merge")

        let cSummary0 = codexDelta(method: "item/reasoning/summaryTextDelta", delta: "a", extraParams: ["summaryIndex": 0])
        let cSummary1 = codexDelta(method: "item/reasoning/summaryTextDelta", delta: "b", extraParams: ["summaryIndex": 1])
        let cSummaryNone = codexDelta(method: "item/reasoning/summaryTextDelta", delta: "b")
        try require(codex.key(cSummary0) != codex.key(cSummary1), "codex: different summaryIndex must not match")
        try require(codex.merge(cSummary0, cSummary1) == nil, "codex: different summaryIndex must not merge")
        try require(codex.key(cSummary0) != codex.key(cSummaryNone), "codex: present vs absent summaryIndex must not match")
        try require(codex.merge(cSummary0, cSummaryNone) == nil, "codex: present vs absent summaryIndex must not merge")

        let cContent0 = codexDelta(method: "item/reasoning/textDelta", delta: "a", extraParams: ["contentIndex": 0])
        let cContent1 = codexDelta(method: "item/reasoning/textDelta", delta: "b", extraParams: ["contentIndex": 1])
        try require(codex.key(cContent0) != codex.key(cContent1), "codex: different contentIndex must not match")
        try require(codex.merge(cContent0, cContent1) == nil, "codex: different contentIndex must not merge")

        let cPartAdded: JSONValue = [
            "method": "item/reasoning/summaryPartAdded",
            "params": ["threadId": "thr-1", "turnId": "turn-1", "itemId": "item-1", "summaryIndex": 1],
        ]
        try require(codex.key(cPartAdded) == nil, "codex: summaryPartAdded must not coalesce")
        let cCompleted: JSONValue = ["method": "item/completed", "params": ["threadId": "thr-1", "item": ["id": "item-1"]]]
        try require(codex.key(cCompleted) == nil, "codex: item/completed must not coalesce")
        let cRequest = codexDelta(method: "item/agentMessage/delta", delta: "a", extraTop: ["id": 9])
        try require(codex.key(cRequest) == nil, "codex: request with id must not coalesce")

        // --- Claude ---
        let claude = StreamCoalescing.claudeStreamJSON
        let claudeKinds: [(String, String)] = [
            ("text_delta", "text"),
            ("thinking_delta", "thinking"),
            ("input_json_delta", "partial_json"),
        ]
        for (deltaType, field) in claudeKinds {
            let a = claudeDelta(deltaType: deltaType, field: field, text: "foo", uuid: "uuid-1")
            let b = claudeDelta(deltaType: deltaType, field: field, text: "bar", uuid: "uuid-2")
            try require(claude.key(a) != nil && claude.key(a) == claude.key(b), "claude: \(deltaType) must match across distinct uuids")
            let merged = claude.merge(a, b)
            try require(merged?["event"]?["delta"]?[field]?.string == "foobar", "claude: \(deltaType) merge must concatenate \(field)")
        }

        // Claude absent session_id and parent_tool_use_id (minimal stream_event shape)
        let cMinA = claudeDelta(sessionID: nil, parentToolUseID: nil, text: "x")
        let cMinB = claudeDelta(sessionID: nil, parentToolUseID: nil, text: "y")
        try require(claude.key(cMinA) != nil && claude.key(cMinA) == claude.key(cMinB), "claude: minimal stream_events must match")
        try require(claude.merge(cMinA, cMinB)?["event"]?["delta"]?["text"]?.string == "xy", "claude: minimal stream_events must merge")

        // Claude negative cases
        let cBase = claudeDelta(sessionID: .string("cs-1"), parentToolUseID: .null, index: 0, deltaType: "text_delta", field: "text", text: "a")
        let cDiffSession = claudeDelta(sessionID: .string("cs-2"), parentToolUseID: .null, index: 0, deltaType: "text_delta", field: "text", text: "b")
        try require(claude.key(cBase) != claude.key(cDiffSession), "claude: different session_id must not match")
        try require(claude.merge(cBase, cDiffSession) == nil, "claude: different session_id must not merge")

        let cSubagent = claudeDelta(sessionID: .string("cs-1"), parentToolUseID: .string("toolu_1"), index: 0, deltaType: "text_delta", field: "text", text: "b")
        let cSubagent2 = claudeDelta(sessionID: .string("cs-1"), parentToolUseID: .string("toolu_2"), index: 0, deltaType: "text_delta", field: "text", text: "b")
        try require(claude.key(cBase) != claude.key(cSubagent), "claude: lead vs subagent must not match")
        try require(claude.merge(cBase, cSubagent) == nil, "claude: lead vs subagent must not merge")
        try require(claude.key(cSubagent) != claude.key(cSubagent2), "claude: different subagents must not match")
        try require(claude.merge(cSubagent, cSubagent2) == nil, "claude: different subagents must not merge")

        let cDiffIndex = claudeDelta(sessionID: .string("cs-1"), parentToolUseID: .null, index: 1, deltaType: "text_delta", field: "text", text: "b")
        try require(claude.key(cBase) != claude.key(cDiffIndex), "claude: different event.index must not match")
        try require(claude.merge(cBase, cDiffIndex) == nil, "claude: different event.index must not merge")

        let cThinking = claudeDelta(sessionID: .string("cs-1"), parentToolUseID: .null, index: 0, deltaType: "thinking_delta", field: "thinking", text: "b")
        try require(claude.key(cBase) != claude.key(cThinking), "claude: different delta.type must not match")
        try require(claude.merge(cBase, cThinking) == nil, "claude: different delta.type must not merge")

        let cSignature = claudeDelta(deltaType: "signature_delta", field: "signature", text: "sig")
        try require(claude.key(cSignature) == nil, "claude: signature_delta must not coalesce")
        let cBlockStart: JSONValue = [
            "type": "stream_event",
            "session_id": "cs-1",
            "parent_tool_use_id": .null,
            "event": ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
        ]
        try require(claude.key(cBlockStart) == nil, "claude: content_block_start must not coalesce")
        let cAssistant: JSONValue = [
            "type": "assistant",
            "session_id": "cs-1",
            "message": ["id": "m1", "content": [["type": "text", "text": "hi"]]],
        ]
        try require(claude.key(cAssistant) == nil, "claude: assistant message must not coalesce")
    }

    // MARK: - 2. No merge while the consumer drains

    static func runNoMergeWhileDraining(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let count = 40
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "interactive-acp", "\(count)"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try process.start()
            var received = 0
            for await frame in process.messages.frames {
                let text = frame.value["params"]?["update"]?["content"]?["text"]?.string
                try require(text == "tok-\(received)|", "expected unmerged tok-\(received)|, got \(String(describing: text))")
                frame.release()
                try require(process.outputBacklogBytes == 0, "expected 0 backlog bytes after releasing frame \(received), got \(process.outputBacklogBytes)")
                received += 1
                process.write(Data("ack\n".utf8))
            }
            try require(received == count, "expected \(count) unmerged frames while draining, got \(received)")
            try require(process.outputBacklogBytes == 0, "expected 0 backlog bytes at end")
            await finishProcess(process)
        } catch {
            await finishProcess(process)
            throw error
        }
    }

    // MARK: - 3. Merges while blocked (+ uncoalesced behavioral negative control)

    static func runMergesWhileBlocked(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let count = 200
        let acpValues = (0..<count).map { acpChunk(text: "chunk-\($0)|") }
        let expectedConcat = (0..<count).map { "chunk-\($0)|" }.joined()
        let acpFile = workURL.appendingPathComponent("acp-burst.jsonl")
        let acpBytes = try writeJSONLines(acpValues, to: acpFile)

        // Behavioral negative control: coalescing == nil must deliver all 200 frames separately.
        let uncoalesced = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", acpFile.path, "--stay-open"],
            directory: workURL,
            environment: env,
            coalescing: nil
        )
        do {
            try uncoalesced.start()
            let queued = await waitUntil(timeout: .seconds(5)) { uncoalesced.outputBacklogBytes == acpBytes }
            try require(queued, "control: expected \(acpBytes) queued bytes, got \(uncoalesced.outputBacklogBytes)")
            var iterator = uncoalesced.messages.frames.makeAsyncIterator()
            var delivered = 0
            var totalBytes = 0
            var text = ""
            while delivered < count {
                guard let frame = await iterator.next() else {
                    throw CheckFailure(message: "control: ended early at \(delivered)/\(count)")
                }
                delivered += 1
                totalBytes += frame.bytes
                text += frame.value["params"]?["update"]?["content"]?["text"]?.string ?? ""
                frame.release()
            }
            try require(delivered == count, "control: expected \(count) uncoalesced frames, got \(delivered)")
            try require(totalBytes == acpBytes, "control: byte sum mismatch \(totalBytes) != \(acpBytes)")
            try require(text == expectedConcat, "control: text mismatch")
            try require(uncoalesced.outputBacklogBytes == 0, "control: expected 0 backlog bytes after release")
            await finishProcess(uncoalesced)
        } catch {
            await finishProcess(uncoalesced)
            throw error
        }

        // Coalesced ACP burst: all 200 deltas must collapse into 1 entry with exact text & byte total.
        let coalesced = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", acpFile.path, "--stay-open"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try coalesced.start()
            let queued = await waitUntil(timeout: .seconds(5)) { coalesced.outputBacklogBytes == acpBytes }
            try require(queued, "acp-blocked: expected \(acpBytes) queued bytes, got \(coalesced.outputBacklogBytes)")
            var iterator = coalesced.messages.frames.makeAsyncIterator()
            guard let frame = await iterator.next() else {
                throw CheckFailure(message: "acp-blocked: missing merged frame")
            }
            let mergedText = frame.value["params"]?["update"]?["content"]?["text"]?.string
            try require(mergedText == expectedConcat, "acp-blocked: merged text did not match exact concatenation")
            try require(frame.bytes == acpBytes, "acp-blocked: expected frame.bytes == \(acpBytes), got \(frame.bytes)")
            try require(frame.hold.bytes == acpBytes, "acp-blocked: expected hold.bytes == \(acpBytes), got \(frame.hold.bytes)")
            try require(coalesced.outputBacklogBytes == acpBytes, "acp-blocked: bytes must remain held until release()")
            frame.release()
            try require(coalesced.outputBacklogBytes == 0, "acp-blocked: expected 0 backlog bytes after release(), got \(coalesced.outputBacklogBytes)")
            // Exactly-once release: releasing a second time must not decrement again.
            frame.release()
            try require(coalesced.outputBacklogBytes == 0, "acp-blocked: second release() corrupted outputBacklogBytes to \(coalesced.outputBacklogBytes)")
            await finishProcess(coalesced)
        } catch {
            await finishProcess(coalesced)
            throw error
        }

        // Coalesced Codex burst: 50 message deltas + 50 command output deltas -> 2 merged frames.
        let codexValues = (0..<50).map { codexDelta(method: "item/agentMessage/delta", itemID: "m1", delta: "m\($0);") }
            + (0..<50).map { codexDelta(method: "item/commandExecution/outputDelta", itemID: "c1", delta: "o\($0)\n") }
        let codexFile = workURL.appendingPathComponent("codex-burst.jsonl")
        let codexBytes = try writeJSONLines(codexValues, to: codexFile)
        let codexProc = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", codexFile.path],
            directory: workURL,
            environment: env,
            coalescing: .codexAppServer
        )
        do {
            try codexProc.start()
            _ = await codexProc.waitForExit()
            let queued = await waitUntil(timeout: .seconds(5)) { codexProc.outputBacklogBytes == codexBytes }
            try require(queued, "codex-blocked: expected \(codexBytes) queued bytes, got \(codexProc.outputBacklogBytes)")
            var frames: [StdioProcess.MessageStream.Frame] = []
            for await frame in codexProc.messages.frames {
                frames.append(frame)
            }
            try require(frames.count == 2, "codex-blocked: expected 2 merged frames, got \(frames.count)")
            try require(frames[0].value["params"]?["delta"]?.string == (0..<50).map { "m\($0);" }.joined(), "codex-blocked: message concat mismatch")
            try require(frames[1].value["params"]?["delta"]?.string == (0..<50).map { "o\($0)\n" }.joined(), "codex-blocked: output concat mismatch")
            try require(frames[0].bytes + frames[1].bytes == codexBytes, "codex-blocked: byte sum mismatch")
            for frame in frames { frame.release() }
            try require(codexProc.outputBacklogBytes == 0, "codex-blocked: expected 0 backlog bytes after release")
            await finishProcess(codexProc)
        } catch {
            await finishProcess(codexProc)
            throw error
        }

        // Coalesced Claude burst: 30 text + 30 thinking + 30 input_json_delta with distinct uuids -> 3 merged frames.
        let claudeValues = (0..<30).map { claudeDelta(index: 0, deltaType: "text_delta", field: "text", text: "t\($0)", uuid: "u-t-\($0)") }
            + (0..<30).map { claudeDelta(index: 1, deltaType: "thinking_delta", field: "thinking", text: "r\($0)", uuid: "u-r-\($0)") }
            + (0..<30).map { claudeDelta(index: 2, deltaType: "input_json_delta", field: "partial_json", text: "j\($0)", uuid: "u-j-\($0)") }
        let claudeFile = workURL.appendingPathComponent("claude-burst.jsonl")
        let claudeBytes = try writeJSONLines(claudeValues, to: claudeFile)
        let claudeProc = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", claudeFile.path],
            directory: workURL,
            environment: env,
            coalescing: .claudeStreamJSON
        )
        do {
            try claudeProc.start()
            _ = await claudeProc.waitForExit()
            let queued = await waitUntil(timeout: .seconds(5)) { claudeProc.outputBacklogBytes == claudeBytes }
            try require(queued, "claude-blocked: expected \(claudeBytes) queued bytes, got \(claudeProc.outputBacklogBytes)")
            var frames: [StdioProcess.MessageStream.Frame] = []
            for await frame in claudeProc.messages.frames {
                frames.append(frame)
            }
            try require(frames.count == 3, "claude-blocked: expected 3 merged frames, got \(frames.count)")
            try require(frames[0].value["event"]?["delta"]?["text"]?.string == (0..<30).map { "t\($0)" }.joined(), "claude-blocked: text concat mismatch")
            try require(frames[1].value["event"]?["delta"]?["thinking"]?.string == (0..<30).map { "r\($0)" }.joined(), "claude-blocked: thinking concat mismatch")
            try require(frames[2].value["event"]?["delta"]?["partial_json"]?.string == (0..<30).map { "j\($0)" }.joined(), "claude-blocked: partial_json concat mismatch")
            try require(frames.reduce(0) { $0 + $1.bytes } == claudeBytes, "claude-blocked: byte sum mismatch")
            for frame in frames { frame.release() }
            try require(claudeProc.outputBacklogBytes == 0, "claude-blocked: expected 0 backlog bytes after release")
            await finishProcess(claudeProc)
        } catch {
            await finishProcess(claudeProc)
            throw error
        }
    }

    // MARK: - 4. Barriers never merge, order preserved, taken entries never touched

    static func runBarriersOrderAndTaken(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let values: [JSONValue] = [
            acpChunk(text: "a1"),
            acpChunk(text: "a2"),
            acpChunk(text: "a3"),
            acpToolCallBarrier(toolID: "t1"),
            acpChunk(text: "b1"),
            acpChunk(text: "b2"),
            acpChunk(kind: "agent_thought_chunk", text: "th1"),
            acpChunk(kind: "agent_thought_chunk", text: "th2"),
            acpChunk(text: "c1", messageID: "m1"),
            acpChunk(text: "c2", messageID: "m2"),
            acpChunk(text: "img", contentType: "image"),
        ]
        let file = workURL.appendingPathComponent("barriers.jsonl")
        let expectedBytes = try writeJSONLines(values, to: file)
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", file.path],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try process.start()
            _ = await process.waitForExit()
            let queued = await waitUntil(timeout: .seconds(5)) { process.outputBacklogBytes == expectedBytes }
            try require(queued, "barriers: expected \(expectedBytes) queued bytes, got \(process.outputBacklogBytes)")
            var frames: [StdioProcess.MessageStream.Frame] = []
            for await frame in process.messages.frames {
                frames.append(frame)
            }
            try require(frames.count == 7, "barriers: expected 7 frames, got \(frames.count)")
            try require(frames[0].value["params"]?["update"]?["content"]?["text"]?.string == "a1a2a3", "barriers: frame 0 mismatch")
            try require(frames[1].value["params"]?["update"]?["sessionUpdate"]?.string == "tool_call", "barriers: frame 1 must be tool_call")
            try require(frames[2].value["params"]?["update"]?["content"]?["text"]?.string == "b1b2", "barriers: frame 2 mismatch")
            try require(frames[3].value["params"]?["update"]?["sessionUpdate"]?.string == "agent_thought_chunk", "barriers: frame 3 kind mismatch")
            try require(frames[3].value["params"]?["update"]?["content"]?["text"]?.string == "th1th2", "barriers: frame 3 text mismatch")
            try require(frames[4].value["params"]?["update"]?["content"]?["text"]?.string == "c1", "barriers: frame 4 mismatch")
            try require(frames[5].value["params"]?["update"]?["content"]?["text"]?.string == "c2", "barriers: frame 5 mismatch")
            try require(frames[6].value["params"]?["update"]?["content"]?["type"]?.string == "image", "barriers: frame 6 must be image")
            try require(frames.reduce(0) { $0 + $1.bytes } == expectedBytes, "barriers: byte total mismatch")
            for frame in frames { frame.release() }
            try require(process.outputBacklogBytes == 0, "barriers: expected 0 backlog bytes after release")
            await finishProcess(process)
        } catch {
            await finishProcess(process)
            throw error
        }

        // Taken entry must never be mutated when identical-key frames arrive later.
        let stage1File = workURL.appendingPathComponent("stage1.jsonl")
        let stage2File = workURL.appendingPathComponent("stage2.jsonl")
        let stage1Bytes = try writeJSONLines([acpChunk(text: "first1"), acpChunk(text: "first2")], to: stage1File)
        let stage2Bytes = try writeJSONLines([acpChunk(text: "second1"), acpChunk(text: "second2")], to: stage2File)
        let staged = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "two-stage", stage1File.path, stage2File.path],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try staged.start()
            let s1Queued = await waitUntil(timeout: .seconds(5)) { staged.outputBacklogBytes == stage1Bytes }
            try require(s1Queued, "taken: expected \(stage1Bytes) bytes for stage 1")
            var iterator = staged.messages.frames.makeAsyncIterator()
            guard let takenFrame = await iterator.next() else {
                throw CheckFailure(message: "taken: missing stage 1 frame")
            }
            try require(takenFrame.value["params"]?["update"]?["content"]?["text"]?.string == "first1first2", "taken: stage 1 text mismatch")
            try require(takenFrame.bytes == stage1Bytes, "taken: stage 1 bytes mismatch")

            // Keep takenFrame unreleased while stage 2 arrives with the exact same coalescing key.
            staged.write(Data("next\n".utf8))
            let s2Queued = await waitUntil(timeout: .seconds(5)) { staged.outputBacklogBytes == stage1Bytes + stage2Bytes }
            try require(s2Queued, "taken: expected \(stage1Bytes + stage2Bytes) bytes with stage 1 held + stage 2 queued")
            try require(takenFrame.value["params"]?["update"]?["content"]?["text"]?.string == "first1first2", "taken: taken entry mutated!")
            try require(takenFrame.hold.bytes == stage1Bytes, "taken: taken hold bytes mutated!")

            takenFrame.release()
            try require(staged.outputBacklogBytes == stage2Bytes, "taken: releasing stage 1 must leave exact stage 2 bytes (\(stage2Bytes)), got \(staged.outputBacklogBytes)")

            guard let secondFrame = await iterator.next() else {
                throw CheckFailure(message: "taken: missing stage 2 frame")
            }
            try require(secondFrame.value["params"]?["update"]?["content"]?["text"]?.string == "second1second2", "taken: stage 2 text mismatch")
            try require(secondFrame.bytes == stage2Bytes, "taken: stage 2 bytes mismatch")
            secondFrame.release()
            let done = await iterator.next()
            try require(done == nil, "taken: expected EOF after stage 2")
            try require(staged.outputBacklogBytes == 0, "taken: expected 0 backlog bytes at end")
            await finishProcess(staged)
        } catch {
            await finishProcess(staged)
            throw error
        }
    }

    // MARK: - 5. 1 MB merged text cap starts a new entry

    static func runOneMBSplit(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let count = 1200
        let chunkSize = 1024
        var values: [JSONValue] = []
        values.reserveCapacity(count)
        var expectedConcat = ""
        expectedConcat.reserveCapacity(count * chunkSize)
        for index in 0..<count {
            let prefix = String(format: "%04d:", index)
            let chunk = prefix + String(repeating: "x", count: chunkSize - prefix.count)
            expectedConcat += chunk
            values.append(acpChunk(text: chunk))
        }
        let file = workURL.appendingPathComponent("one-mb.jsonl")
        let expectedBytes = try writeJSONLines(values, to: file)
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", file.path],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try process.start()
            _ = await process.waitForExit()
            let queued = await waitUntil(timeout: .seconds(10)) { process.outputBacklogBytes == expectedBytes }
            try require(queued, "one-mb-split: expected \(expectedBytes) queued bytes, got \(process.outputBacklogBytes)")
            var frames: [StdioProcess.MessageStream.Frame] = []
            for await frame in process.messages.frames {
                frames.append(frame)
            }
            try require(frames.count == 2, "one-mb-split: expected 2 frames across 1 MB boundary, got \(frames.count)")
            let text0 = frames[0].value["params"]?["update"]?["content"]?["text"]?.string ?? ""
            let text1 = frames[1].value["params"]?["update"]?["content"]?["text"]?.string ?? ""
            try require(text0.utf8.count == 1024 * 1024, "one-mb-split: first frame must cap at 1 MB (1048576), got \(text0.utf8.count)")
            try require(text1.utf8.count == (count - 1024) * chunkSize, "one-mb-split: second frame byte count mismatch (\(text1.utf8.count))")
            try require(text0 + text1 == expectedConcat, "one-mb-split: combined text mismatch")
            try require(frames[0].bytes + frames[1].bytes == expectedBytes, "one-mb-split: byte total mismatch")
            for frame in frames {
                frame.release()
                frame.release()
            }
            try require(process.outputBacklogBytes == 0, "one-mb-split: expected 0 backlog bytes after release")
            await finishProcess(process)
        } catch {
            await finishProcess(process)
            throw error
        }
    }

    // MARK: - 6. messages releases hold on take + nextBatch drains in capped chunks

    static func runMessagesAndBatch(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        // Part A: process.messages releases coalesced hold immediately on take.
        let mergeValues = (0..<50).map { acpChunk(text: "v\($0).") }
        let mergeFile = workURL.appendingPathComponent("messages-merge.jsonl")
        let mergeBytes = try writeJSONLines(mergeValues, to: mergeFile)
        let msgProc = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", mergeFile.path, "--stay-open"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try msgProc.start()
            let queued = await waitUntil(timeout: .seconds(5)) { msgProc.outputBacklogBytes == mergeBytes }
            try require(queued, "messages-take: expected \(mergeBytes) queued bytes, got \(msgProc.outputBacklogBytes)")
            var iterator = msgProc.messages.makeAsyncIterator()
            guard let message = await iterator.next() else {
                throw CheckFailure(message: "messages-take: missing message")
            }
            try require(msgProc.outputBacklogBytes == 0, "messages-take: hold must release on take, got \(msgProc.outputBacklogBytes)")
            let expected = (0..<50).map { "v\($0)." }.joined()
            try require(message["params"]?["update"]?["content"]?["text"]?.string == expected, "messages-take: text mismatch")
            await finishProcess(msgProc)
        } catch {
            await finishProcess(msgProc)
            throw error
        }

        // Part B: nextBatch(maxCount: 256) drains 300 distinct barriers as 256 + 44 in exact order.
        let totalBarriers = 300
        let barrierValues = (0..<totalBarriers).map { acpToolCallBarrier(toolID: "b-\($0)") }
        let barrierFile = workURL.appendingPathComponent("batch-barriers.jsonl")
        let barrierBytes = try writeJSONLines(barrierValues, to: barrierFile)
        let batchProc = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", barrierFile.path],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try batchProc.start()
            _ = await batchProc.waitForExit()
            let queued = await waitUntil(timeout: .seconds(5)) { batchProc.outputBacklogBytes == barrierBytes }
            try require(queued, "nextBatch: expected \(barrierBytes) queued bytes, got \(batchProc.outputBacklogBytes)")
            var iterator = batchProc.messages.frames.makeAsyncIterator()
            guard let batch1 = await iterator.nextBatch(maxCount: 256) else {
                throw CheckFailure(message: "nextBatch: missing batch 1")
            }
            try require(batch1.frames.count == 256 && batch1.hasMore, "nextBatch: expected 256 + hasMore=true, got \(batch1.frames.count), hasMore=\(batch1.hasMore)")
            guard let batch2 = await iterator.nextBatch(maxCount: 256) else {
                throw CheckFailure(message: "nextBatch: missing batch 2")
            }
            try require(batch2.frames.count == 44 && !batch2.hasMore, "nextBatch: expected 44 + hasMore=false, got \(batch2.frames.count), hasMore=\(batch2.hasMore)")
            let batch3 = await iterator.nextBatch(maxCount: 256)
            try require(batch3 == nil, "nextBatch: expected nil after draining all 300")
            let all = batch1.frames + batch2.frames
            for (index, frame) in all.enumerated() {
                try require(frame.value["params"]?["update"]?["toolCallId"]?.string == "b-\(index)", "nextBatch: out-of-order frame at \(index)")
                frame.release()
            }
            try require(batchProc.outputBacklogBytes == 0, "nextBatch: expected 0 backlog bytes after release")
            await finishProcess(batchProc)
        } catch {
            await finishProcess(batchProc)
            throw error
        }
    }

    // MARK: - 7. 256 MB outputBacklogLimit still fails with coalescing enabled

    static func runBacklogLimitFails(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let cap = 4096
        let expectedReason = "The agent output backlog exceeded 256 MB."
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "flood-acp", "128", "200", "--stay-open"],
            directory: workURL,
            environment: env,
            outputBacklogLimit: cap,
            coalescing: .acpSessionUpdate
        )
        do {
            try process.start()
            let failed = await waitUntil(timeout: .seconds(5)) { process.failureReason != nil }
            try require(failed, "backlog-limit: expected process to fail on raw-byte cap \(cap)")
            try require(
                process.failureReason == expectedReason,
                "backlog-limit: expected failureReason \(expectedReason), got \(process.failureReason ?? "nil")"
            )
            try require(process.outputBacklogBytes > 0 && process.outputBacklogBytes <= cap, "backlog-limit: unexpected held bytes \(process.outputBacklogBytes)")
            var mergedFrames = 0
            for await frame in process.messages.frames {
                mergedFrames += 1
                frame.release()
            }
            try require(mergedFrames >= 1, "backlog-limit: expected already-queued merged frame to drain before finish")
            try require(process.outputBacklogBytes == 0, "backlog-limit: expected 0 backlog bytes after draining, got \(process.outputBacklogBytes)")
            await finishProcess(process)
        } catch {
            await finishProcess(process)
            throw error
        }
    }

    // MARK: - 8. EOF drains then finishes

    static func runEOFDrainsThenFinishes(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let values = (0..<50).map { acpChunk(text: "p\($0)") }
            + [acpToolCallBarrier(toolID: "mid")]
            + (0..<20).map { acpChunk(text: "q\($0)") }
        let file = workURL.appendingPathComponent("eof.jsonl")
        let expectedBytes = try writeJSONLines(values, to: file)
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", file.path],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try process.start()
            let status = await process.waitForExit()
            try require(status == 0, "eof: expected child exit 0, got \(status)")
            let queued = await waitUntil(timeout: .seconds(5)) { process.outputBacklogBytes == expectedBytes }
            try require(queued, "eof: expected \(expectedBytes) queued bytes after exit, got \(process.outputBacklogBytes)")
            // Give the stdout EOF handler a moment to finish the queue before draining.
            try? await Task.sleep(for: .milliseconds(30))
            var frames: [StdioProcess.MessageStream.Frame] = []
            for await frame in process.messages.frames {
                frames.append(frame)
            }
            try require(frames.count == 3, "eof: expected 3 frames drained before EOF, got \(frames.count)")
            try require(frames[0].value["params"]?["update"]?["content"]?["text"]?.string == (0..<50).map { "p\($0)" }.joined(), "eof: frame 0 mismatch")
            try require(frames[1].value["params"]?["update"]?["toolCallId"]?.string == "mid", "eof: frame 1 barrier mismatch")
            try require(frames[2].value["params"]?["update"]?["content"]?["text"]?.string == (0..<20).map { "q\($0)" }.joined(), "eof: frame 2 mismatch")
            for frame in frames { frame.release() }
            try require(process.outputBacklogBytes == 0, "eof: expected 0 backlog bytes after release")
            await finishProcess(process)
        } catch {
            await finishProcess(process)
            throw error
        }
    }

    // MARK: - 9. Cancellation and early consumer drop release queued holds

    static func runCancellationReleasesHolds(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        // Subcase A: cancelled task clears all queued holds immediately.
        let values = (0..<20).map { acpChunk(text: "c\($0)") }
            + (0..<5).map { acpToolCallBarrier(toolID: "bar-\($0)") }
        let file = workURL.appendingPathComponent("cancel.jsonl")
        let expectedBytes = try writeJSONLines(values, to: file)
        let procA = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", file.path, "--stay-open"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try procA.start()
            let queued = await waitUntil(timeout: .seconds(5)) { procA.outputBacklogBytes == expectedBytes }
            try require(queued, "cancel-A: expected \(expectedBytes) queued bytes, got \(procA.outputBacklogBytes)")
            let consumer = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                var count = 0
                for await _ in procA.messages {
                    count += 1
                }
                return count
            }
            let seen = await consumer.value
            try require(seen == 0, "cancel-A: pre-cancelled consumer should receive 0 frames, got \(seen)")
            try require(procA.outputBacklogBytes == 0, "cancel-A: expected 0 backlog bytes after cancellation, got \(procA.outputBacklogBytes)")
            await finishProcess(procA)
        } catch {
            await finishProcess(procA)
            throw error
        }

        // Subcase B: cancelling while parked awaiting next frame wakes up cleanly.
        let singleFile = workURL.appendingPathComponent("single.jsonl")
        _ = try writeJSONLines([acpChunk(text: "only")], to: singleFile)
        let procB = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", singleFile.path, "--stay-open"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try procB.start()
            let gotFirst = AsyncStream.makeStream(of: Void.self)
            let consumer = Task {
                var iterator = procB.messages.frames.makeAsyncIterator()
                if let first = await iterator.next() {
                    first.release()
                    gotFirst.continuation.yield(())
                    gotFirst.continuation.finish()
                }
                // Parks here because child stays open with no further output.
                return await iterator.next() == nil
            }
            var waitIter = gotFirst.stream.makeAsyncIterator()
            _ = await waitIter.next()
            try? await Task.sleep(for: .milliseconds(25))
            consumer.cancel()
            let endedCleanly = await consumer.value
            try require(endedCleanly, "cancel-B: parked consumer must return nil on cancellation")
            try require(procB.outputBacklogBytes == 0, "cancel-B: expected 0 backlog bytes after parked cancellation")
            await finishProcess(procB)
        } catch {
            await finishProcess(procB)
            throw error
        }

        // Subcase C: breaking early out of `for await` drops iterator and releases queued holds.
        func consumeOneFrameAndDrop(_ process: StdioProcess) async {
            for await frame in process.messages.frames {
                frame.release()
                break
            }
        }
        let procC = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "burst-file", file.path, "--stay-open"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try procC.start()
            let queued = await waitUntil(timeout: .seconds(5)) { procC.outputBacklogBytes == expectedBytes }
            try require(queued, "cancel-C: expected \(expectedBytes) queued bytes, got \(procC.outputBacklogBytes)")
            await consumeOneFrameAndDrop(procC)
            try require(procC.outputBacklogBytes == 0, "cancel-C: breaking out of loop must release remaining queued holds, got \(procC.outputBacklogBytes)")
            await finishProcess(procC)
        } catch {
            await finishProcess(procC)
            throw error
        }
    }

    // MARK: - 10. MainActor isolation preserved across next(isolation:) and nextBatch

    @MainActor
    static func runMainActorIsolation(
        workURL: URL,
        pythonURL: URL,
        peerPath: String,
        env: [String: String]
    ) async throws {
        let count = 10
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "interactive-acp", "\(count)"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try process.start()
            var iterator = process.messages.frames.makeAsyncIterator()
            var received = 0
            while let batch = await iterator.nextBatch(maxCount: 16) {
                MainActor.assertIsolated()
                for frame in batch.frames {
                    frame.release()
                    received += 1
                    process.write(Data("ack\n".utf8))
                }
            }
            MainActor.assertIsolated()
            try require(received == count, "main-actor-isolation: expected \(count) frames, got \(received)")
            await finishProcess(process)
        } catch {
            await finishProcess(process)
            throw error
        }

        // Also verify `process.messages` `next(isolation:)` stays isolated on @MainActor.
        let singleProcess = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", "-u", peerPath, "interactive-acp", "5"],
            directory: workURL,
            environment: env,
            coalescing: .acpSessionUpdate
        )
        do {
            try singleProcess.start()
            var seen = 0
            for await _ in singleProcess.messages {
                MainActor.assertIsolated()
                seen += 1
                singleProcess.write(Data("ack\n".utf8))
            }
            MainActor.assertIsolated()
            try require(seen == 5, "main-actor-isolation: expected 5 messages, got \(seen)")
            await finishProcess(singleProcess)
        } catch {
            await finishProcess(singleProcess)
            throw error
        }
    }
}
