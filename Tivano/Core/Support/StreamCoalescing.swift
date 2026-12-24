import Foundation

/// Coalesces adjacent queued stdout frames that represent append-only stream deltas
/// before they reach the main actor.
struct StreamCoalescing: Sendable {
    static let defaultMaxMergedTextBytes = 1024 * 1024

    let maxMergedTextBytes: Int
    let key: @Sendable (JSONValue) -> String?
    let merge: @Sendable (JSONValue, JSONValue) -> JSONValue?
    private let mergeInPlace: (@Sendable (inout JSONValue, JSONValue) -> Bool)?

    init(
        maxMergedTextBytes: Int = defaultMaxMergedTextBytes,
        key: @escaping @Sendable (JSONValue) -> String?,
        merge: @escaping @Sendable (JSONValue, JSONValue) -> JSONValue?
    ) {
        self.maxMergedTextBytes = max(0, maxMergedTextBytes)
        self.key = key
        self.merge = merge
        self.mergeInPlace = nil
    }

    private init(
        maxMergedTextBytes: Int,
        key: @escaping @Sendable (JSONValue) -> String?,
        mergeInPlace: @escaping @Sendable (inout JSONValue, JSONValue) -> Bool
    ) {
        self.maxMergedTextBytes = max(0, maxMergedTextBytes)
        self.key = key
        self.merge = { lhs, rhs in
            var combined = lhs
            guard mergeInPlace(&combined, rhs) else { return nil }
            return combined
        }
        self.mergeInPlace = mergeInPlace
    }

    /// Merges `incoming` into `existing` in place, returning `false` if the two frames
    /// must remain separate entries (for example, when a differing field or the merged
    /// text cap prevents merging).
    func mergeInto(_ existing: inout JSONValue, appending incoming: JSONValue) -> Bool {
        if let mergeInPlace {
            return mergeInPlace(&existing, incoming)
        }
        guard let merged = merge(existing, incoming) else { return false }
        existing = merged
        return true
    }

    /// ACP `session/update` notifications carrying `agent_message_chunk` or
    /// `agent_thought_chunk` text blocks. Any differing sibling field prevents merging.
    static let acpSessionUpdate = makeACPSessionUpdate()

    /// Codex `app-server` delta notifications whose `CodexSession` handler appends
    /// `params.delta` to the same item.
    static let codexAppServer = makeCodexAppServer()

    /// Claude Code `--output-format stream-json` `stream_event` `content_block_delta`
    /// frames carrying `text_delta`, `thinking_delta`, or `input_json_delta`.
    static let claudeStreamJSON = makeClaudeStreamJSON()

    static func makeACPSessionUpdate(maxMergedTextBytes: Int = defaultMaxMergedTextBytes) -> StreamCoalescing {
        let limit = max(0, maxMergedTextBytes)
        return StreamCoalescing(
            maxMergedTextBytes: limit,
            key: { value in
                guard case .object(let top) = value,
                      top["id"] == nil,
                      top["result"] == nil,
                      top["error"] == nil,
                      top["method"]?.string == "session/update",
                      case .object(let params)? = top["params"],
                      let sessionID = params["sessionId"]?.string,
                      case .object(let update)? = params["update"],
                      let kind = update["sessionUpdate"]?.string,
                      kind == "agent_message_chunk" || kind == "agent_thought_chunk",
                      case .object(let content)? = update["content"],
                      content["type"]?.string == "text",
                      content["text"]?.string != nil else {
                    return nil
                }
                if top.count == 3, top["jsonrpc"]?.string == "2.0",
                   params.count == 2,
                   update.count == 2,
                   content.count == 2 {
                    return "acp:std:\(sessionID.utf8.count):\(sessionID):\(kind)"
                }
                var strippedContent = content
                strippedContent.removeValue(forKey: "text")
                var strippedUpdate = update
                strippedUpdate["content"] = .object(strippedContent)
                var strippedParams = params
                strippedParams["update"] = .object(strippedUpdate)
                var strippedTop = top
                strippedTop["params"] = .object(strippedParams)
                let extra = canonicalSignature(.object(strippedTop))
                return "acp:ext:\(sessionID.utf8.count):\(sessionID):\(kind):\(extra)"
            },
            mergeInPlace: { lhs, rhs in
                guard let rhsText = acpMergeableIncomingText(lhs: lhs, rhs: rhs, limit: limit) else {
                    return false
                }
                guard var top = takeRootObject(from: &lhs),
                      var params = takeObject(from: &top, key: "params"),
                      var update = takeObject(from: &params, key: "update"),
                      var content = takeObject(from: &update, key: "content"),
                      var text = takeString(from: &content, key: "text") else {
                    return false
                }
                text += rhsText
                content["text"] = .string(text)
                update["content"] = .object(content)
                params["update"] = .object(update)
                top["params"] = .object(params)
                lhs = .object(top)
                return true
            }
        )
    }

    static func makeCodexAppServer(maxMergedTextBytes: Int = defaultMaxMergedTextBytes) -> StreamCoalescing {
        let limit = max(0, maxMergedTextBytes)
        return StreamCoalescing(
            maxMergedTextBytes: limit,
            key: { value in
                guard case .object(let top) = value,
                      top["id"] == nil,
                      top["result"] == nil,
                      top["error"] == nil,
                      let method = top["method"]?.string,
                      codexDeltaMethods.contains(method),
                      case .object(let params)? = top["params"],
                      let itemID = params["itemId"]?.string,
                      params["delta"]?.string != nil else {
                    return nil
                }
                var key = "codex:\(method.utf8.count):\(method):"
                appendOptionalKeyField(params["threadId"], to: &key)
                appendOptionalKeyField(params["turnId"], to: &key)
                key.append("s\(itemID.utf8.count):\(itemID);")
                appendCodexIndexFields(from: params, to: &key)
                return key
            },
            mergeInPlace: { lhs, rhs in
                guard let rhsDelta = codexMergeableIncomingDelta(lhs: lhs, rhs: rhs, limit: limit) else {
                    return false
                }
                guard var top = takeRootObject(from: &lhs),
                      var params = takeObject(from: &top, key: "params"),
                      var delta = takeString(from: &params, key: "delta") else {
                    return false
                }
                delta += rhsDelta
                params["delta"] = .string(delta)
                top["params"] = .object(params)
                lhs = .object(top)
                return true
            }
        )
    }

    static func makeClaudeStreamJSON(maxMergedTextBytes: Int = defaultMaxMergedTextBytes) -> StreamCoalescing {
        let limit = max(0, maxMergedTextBytes)
        return StreamCoalescing(
            maxMergedTextBytes: limit,
            key: { value in
                guard case .object(let top) = value,
                      top["type"]?.string == "stream_event",
                      case .object(let event)? = top["event"],
                      event["type"]?.string == "content_block_delta",
                      let index = event["index"]?.int,
                      case .object(let delta)? = event["delta"],
                      let deltaType = delta["type"]?.string,
                      let field = claudeDeltaField(for: deltaType),
                      delta[field]?.string != nil else {
                    return nil
                }
                var key = "claude:"
                appendOptionalKeyField(top["session_id"], to: &key)
                appendOptionalKeyField(top["parent_tool_use_id"], to: &key)
                key.append("i\(index);\(deltaType.utf8.count):\(deltaType)")
                return key
            },
            mergeInPlace: { lhs, rhs in
                guard let incoming = claudeMergeableIncomingDelta(lhs: lhs, rhs: rhs, limit: limit) else {
                    return false
                }
                guard var top = takeRootObject(from: &lhs),
                      var event = takeObject(from: &top, key: "event"),
                      var delta = takeObject(from: &event, key: "delta"),
                      var text = takeString(from: &delta, key: incoming.field) else {
                    return false
                }
                text += incoming.text
                delta[incoming.field] = .string(text)
                if let estimatedTokens = incoming.estimatedTokens {
                    delta["estimated_tokens"] = .int(estimatedTokens)
                }
                if let estimatedTokensDelta = incoming.estimatedTokensDelta {
                    delta["estimated_tokens_delta"] = .int(estimatedTokensDelta)
                }
                event["delta"] = .object(delta)
                top["event"] = .object(event)
                lhs = .object(top)
                return true
            }
        )
    }

    // MARK: - Rule Helpers

    private static let codexDeltaMethods: Set<String> = [
        "item/agentMessage/delta",
        "item/reasoning/summaryTextDelta",
        "item/reasoning/textDelta",
        "item/commandExecution/outputDelta",
        "item/plan/delta",
    ]

    private static func isCodexIndexField(_ key: String) -> Bool {
        key == "index" || key.hasSuffix("Index") || key.hasSuffix("_index")
    }

    private static func appendCodexIndexFields(from params: [String: JSONValue], to out: inout String) {
        var indexKeys: [String] = []
        for field in params.keys where isCodexIndexField(field) {
            indexKeys.append(field)
        }
        guard !indexKeys.isEmpty else { return }
        indexKeys.sort()
        for field in indexKeys {
            out.append("\(field.utf8.count):\(field)=")
            if let value = params[field] {
                appendCanonical(value, to: &out)
            }
        }
    }

    private static func claudeDeltaField(for deltaType: String) -> String? {
        switch deltaType {
        case "text_delta": "text"
        case "thinking_delta": "thinking"
        case "input_json_delta": "partial_json"
        default: nil
        }
    }

    private static func acpMergeableIncomingText(lhs: JSONValue, rhs: JSONValue, limit: Int) -> String? {
        guard case .object(let lhsTop) = lhs,
              case .object(let rhsTop) = rhs,
              lhsTop["id"] == nil,
              lhsTop["result"] == nil,
              lhsTop["error"] == nil,
              rhsTop["id"] == nil,
              rhsTop["result"] == nil,
              rhsTop["error"] == nil,
              lhsTop["method"]?.string == "session/update",
              rhsTop["method"]?.string == "session/update",
              case .object(let lhsParams)? = lhsTop["params"],
              case .object(let rhsParams)? = rhsTop["params"],
              lhsParams["sessionId"]?.string != nil,
              case .object(let lhsUpdate)? = lhsParams["update"],
              case .object(let rhsUpdate)? = rhsParams["update"],
              let kind = lhsUpdate["sessionUpdate"]?.string,
              kind == "agent_message_chunk" || kind == "agent_thought_chunk",
              case .object(let lhsContent)? = lhsUpdate["content"],
              case .object(let rhsContent)? = rhsUpdate["content"],
              lhsContent["type"]?.string == "text",
              let lhsText = lhsContent["text"]?.string,
              let rhsText = rhsContent["text"]?.string,
              dictionariesEqual(lhsTop, rhsTop, ignoring: "params"),
              dictionariesEqual(lhsParams, rhsParams, ignoring: "update"),
              dictionariesEqual(lhsUpdate, rhsUpdate, ignoring: "content"),
              dictionariesEqual(lhsContent, rhsContent, ignoring: "text"),
              canConcatenate(lhsText, rhsText, limit: limit) else {
            return nil
        }
        return rhsText
    }

    private static func codexMergeableIncomingDelta(lhs: JSONValue, rhs: JSONValue, limit: Int) -> String? {
        guard case .object(let lhsTop) = lhs,
              case .object(let rhsTop) = rhs,
              lhsTop["id"] == nil,
              lhsTop["result"] == nil,
              lhsTop["error"] == nil,
              rhsTop["id"] == nil,
              rhsTop["result"] == nil,
              rhsTop["error"] == nil,
              let method = lhsTop["method"]?.string,
              rhsTop["method"]?.string == method,
              codexDeltaMethods.contains(method),
              case .object(let lhsParams)? = lhsTop["params"],
              case .object(let rhsParams)? = rhsTop["params"],
              let itemID = lhsParams["itemId"]?.string,
              rhsParams["itemId"]?.string == itemID,
              lhsParams["threadId"] == rhsParams["threadId"],
              lhsParams["turnId"] == rhsParams["turnId"],
              codexIndexFieldsEqual(lhsParams, rhsParams),
              let lhsDelta = lhsParams["delta"]?.string,
              let rhsDelta = rhsParams["delta"]?.string,
              canConcatenate(lhsDelta, rhsDelta, limit: limit) else {
            return nil
        }
        return rhsDelta
    }

    private static func codexIndexFieldsEqual(_ lhs: [String: JSONValue], _ rhs: [String: JSONValue]) -> Bool {
        var lhsIndexCount = 0
        for (key, value) in lhs where isCodexIndexField(key) {
            lhsIndexCount += 1
            guard rhs[key] == value else { return false }
        }
        var rhsIndexCount = 0
        for key in rhs.keys where isCodexIndexField(key) {
            rhsIndexCount += 1
        }
        return lhsIndexCount == rhsIndexCount
    }

    private static func claudeMergeableIncomingDelta(
        lhs: JSONValue,
        rhs: JSONValue,
        limit: Int
    ) -> (field: String, text: String, estimatedTokens: Int?, estimatedTokensDelta: Int?)? {
        guard case .object(let lhsTop) = lhs,
              case .object(let rhsTop) = rhs,
              lhsTop["type"]?.string == "stream_event",
              rhsTop["type"]?.string == "stream_event",
              lhsTop["session_id"] == rhsTop["session_id"],
              lhsTop["parent_tool_use_id"] == rhsTop["parent_tool_use_id"],
              case .object(let lhsEvent)? = lhsTop["event"],
              case .object(let rhsEvent)? = rhsTop["event"],
              lhsEvent["type"]?.string == "content_block_delta",
              rhsEvent["type"]?.string == "content_block_delta",
              let index = lhsEvent["index"]?.int,
              rhsEvent["index"]?.int == index,
              case .object(let lhsDelta)? = lhsEvent["delta"],
              case .object(let rhsDelta)? = rhsEvent["delta"],
              let deltaType = lhsDelta["type"]?.string,
              rhsDelta["type"]?.string == deltaType,
              let field = claudeDeltaField(for: deltaType),
              let lhsText = lhsDelta[field]?.string,
              let rhsText = rhsDelta[field]?.string,
              canConcatenate(lhsText, rhsText, limit: limit) else {
            return nil
        }
        let estimatedTokens: Int?
        let estimatedTokensDelta: Int?
        if deltaType == "thinking_delta" {
            if let rhsEst = rhsDelta["estimated_tokens"]?.int {
                estimatedTokens = lhsDelta["estimated_tokens"]?.int.map { max($0, rhsEst) } ?? rhsEst
            } else {
                estimatedTokens = nil
            }
            if let rhsInc = rhsDelta["estimated_tokens_delta"]?.int {
                estimatedTokensDelta = lhsDelta["estimated_tokens_delta"]?.int.map { $0 + rhsInc } ?? rhsInc
            } else {
                estimatedTokensDelta = nil
            }
        } else {
            estimatedTokens = nil
            estimatedTokensDelta = nil
        }
        return (field, rhsText, estimatedTokens, estimatedTokensDelta)
    }

    private static func canConcatenate(_ lhs: String, _ rhs: String, limit: Int) -> Bool {
        let lhsBytes = lhs.utf8.count
        let rhsBytes = rhs.utf8.count
        return lhsBytes < limit && lhsBytes <= limit - rhsBytes
    }

    private static func dictionariesEqual(
        _ lhs: [String: JSONValue],
        _ rhs: [String: JSONValue],
        ignoring ignoredKey: String
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (key, value) in lhs where key != ignoredKey {
            guard rhs[key] == value else { return false }
        }
        return true
    }

    private static func takeRootObject(from value: inout JSONValue) -> [String: JSONValue]? {
        var extracted: JSONValue = .null
        swap(&value, &extracted)
        if case .object(let dict) = extracted { return dict }
        swap(&value, &extracted)
        return nil
    }

    private static func takeObject(from dict: inout [String: JSONValue], key: String) -> [String: JSONValue]? {
        guard let removed = dict.removeValue(forKey: key) else { return nil }
        if case .object(let child) = removed { return child }
        dict[key] = removed
        return nil
    }

    private static func takeString(from dict: inout [String: JSONValue], key: String) -> String? {
        guard let removed = dict.removeValue(forKey: key) else { return nil }
        if case .string(let text) = removed { return text }
        dict[key] = removed
        return nil
    }

    private static func appendOptionalKeyField(_ value: JSONValue?, to out: inout String) {
        if let value {
            out.append("p:")
            appendCanonical(value, to: &out)
        } else {
            out.append("a;")
        }
    }

    private static func canonicalSignature(_ value: JSONValue) -> String {
        var out = ""
        appendCanonical(value, to: &out)
        return out
    }

    private static func appendCanonical(_ value: JSONValue, to out: inout String) {
        switch value {
        case .null:
            out.append("n;")
        case .bool(let flag):
            out.append(flag ? "b1;" : "b0;")
        case .int(let number):
            out.append("i\(number);")
        case .double(let number):
            out.append("d\(number.bitPattern);")
        case .string(let text):
            out.append("s\(text.utf8.count):\(text);")
        case .array(let elements):
            out.append("a\(elements.count)[")
            for element in elements {
                appendCanonical(element, to: &out)
            }
            out.append("]")
        case .object(let members):
            out.append("o\(members.count){")
            for key in members.keys.sorted() {
                out.append("\(key.utf8.count):\(key)=")
                if let member = members[key] {
                    appendCanonical(member, to: &out)
                }
            }
            out.append("}")
        }
    }
}
