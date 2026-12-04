import Foundation

/// ACP form elicitation across ACP agents (Antigravity, Kimi Code, MiniMax Code, etc.).
struct ACPQuestionForm {
    private struct RawField {
        let key: String
        let title: String?
        let description: String?
        let choices: [QuestionRequest.Choice]
        let multiple: Bool
        let isSecret: Bool
    }

    let questions: [QuestionRequest.Question]
    let required: Set<String>
    private let wireValues: [String: [String: String]]
    private let otherFieldKeys: [String: String]

    init?(_ params: JSONValue) {
        guard params["mode"]?.string == nil || params["mode"]?.string == "form",
              let schema = params["requestedSchema"], schema["type"]?.string == "object",
              let properties = schema["properties"]?.object, !properties.isEmpty else { return nil }
        let required = Set((schema["required"]?.array ?? []).compactMap(\.string))
        guard required.isSubset(of: Set(properties.keys)) else { return nil }

        var rawFields: [RawField] = []
        var mappings: [String: [String: String]] = [:]
        for key in properties.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            guard let field = properties[key], let type = field["type"]?.string,
                  type == "string" || type == "array" else { return nil }
            let multiple = type == "array"
            let choicesSchema = multiple ? field["items"] ?? .null : field
            let variants = choicesSchema["oneOf"]?.array ?? choicesSchema["anyOf"]?.array
            var choices: [QuestionRequest.Choice] = []
            var wireMap: [String: String] = [:]
            if let variants {
                for option in variants {
                    guard let value = option["const"]?.string else { return nil }
                    let label = option["title"]?.string?.trimmed.nilIfEmpty ?? value
                    guard wireMap[label] == nil else { return nil }
                    wireMap[label] = value
                    let detail = option["description"]?.string?.trimmed.nilIfEmpty
                    choices.append(.init(label: label, detail: detail))
                }
            } else {
                let values = choicesSchema["enum"]?.array ?? []
                guard values.allSatisfy({ $0.string != nil }) else { return nil }
                let names = choicesSchema["enumNames"]?.array ?? []
                for (index, raw) in values.enumerated() {
                    let value = raw.string!
                    let label = (index < names.count ? names[index].string?.trimmed.nilIfEmpty : nil) ?? value
                    guard wireMap[label] == nil else { return nil }
                    wireMap[label] = value
                    choices.append(.init(label: label, detail: nil))
                }
            }
            guard !multiple || !choices.isEmpty else { return nil }
            if !wireMap.isEmpty {
                mappings[key] = wireMap
            }
            rawFields.append(RawField(
                key: key,
                title: field["title"]?.string?.trimmed.nilIfEmpty,
                description: field["description"]?.string?.trimmed.nilIfEmpty,
                choices: choices,
                multiple: multiple,
                isSecret: field["format"]?.string == "password"
            ))
        }

        let rawByKey = Dictionary(uniqueKeysWithValues: rawFields.map { ($0.key, $0) })
        var otherKeys: [String: String] = [:]
        var absorbedKeys: Set<String> = []
        for base in rawFields where !base.choices.isEmpty && !required.contains(base.key) {
            let companionKey = "\(base.key)_other"
            guard let companion = rawByKey[companionKey],
                  !companion.multiple,
                  companion.choices.isEmpty,
                  !companion.isSecret,
                  !required.contains(companion.key) else { continue }
            otherKeys[base.key] = companion.key
            absorbedKeys.insert(companion.key)
        }
        let primaryFields = rawFields.filter { !absorbedKeys.contains($0.key) }

        let rawMessage = params["message"]?.string?.trimmed.nilIfEmpty
        let envelopeMessage: String? = rawMessage.flatMap { text in
            text.range(of: #"^the agent has (?:a|\d+) questions?\.?$"#, options: [.regularExpression, .caseInsensitive]) == nil ? text : nil
        }
        let envelopeLines = envelopeMessage?.components(separatedBy: "\n").compactMap { $0.trimmed.nilIfEmpty } ?? []

        var parsed: [QuestionRequest.Question] = []
        for (index, field) in primaryFields.enumerated() {
            let perFieldMessage: String?
            if let envelopeMessage {
                if primaryFields.count == 1 {
                    perFieldMessage = envelopeMessage
                } else if envelopeLines.count == primaryFields.count {
                    perFieldMessage = envelopeLines[index]
                } else {
                    perFieldMessage = nil
                }
            } else {
                perFieldMessage = nil
            }

            let title = field.title
            let description = field.description
            let header: String
            let prompt: String
            if let description {
                header = (title != description ? title : nil) ?? ""
                prompt = description
            } else if let title {
                if let perFieldMessage, perFieldMessage != title {
                    header = title
                    prompt = perFieldMessage
                } else {
                    header = ""
                    prompt = title
                }
            } else if let perFieldMessage {
                header = ""
                prompt = perFieldMessage
            } else if let envelopeMessage {
                header = primaryFields.count > 1 ? field.key : ""
                prompt = envelopeMessage
            } else {
                header = ""
                prompt = field.key
            }

            parsed.append(.init(
                id: field.key,
                header: header,
                prompt: prompt,
                choices: field.choices,
                allowsMultiple: field.multiple,
                allowsOther: field.choices.isEmpty || otherKeys[field.key] != nil,
                isSecret: field.isSecret
            ))
        }

        self.questions = parsed
        self.required = required
        self.wireValues = mappings
        self.otherFieldKeys = otherKeys
    }

    func response(answers: [String: [String]], written: [String: String] = [:]) -> JSONValue? {
        var content: [String: JSONValue] = [:]
        for question in questions {
            var values = answers[question.id] ?? []
            let explicitOther = written[question.id]?.trimmed.nilIfEmpty
            if values.isEmpty, explicitOther == nil {
                guard !required.contains(question.id) else { return nil }
                continue
            }
            if question.choices.isEmpty {
                let textValues = values.isEmpty ? (explicitOther.map { [$0] } ?? []) : values
                guard question.allowsMultiple || textValues.count == 1 else { return nil }
                content[question.id] = question.allowsMultiple
                    ? .array(textValues.map(JSONValue.string))
                    : .string(textValues[0])
                continue
            }
            let map = wireValues[question.id] ?? [:]
            let otherKey = otherFieldKeys[question.id]
            let pickedWire: [String]
            let otherText: String?
            if let explicitOther {
                guard otherKey != nil else { return nil }
                if values.last == explicitOther {
                    values.removeLast()
                }
                if !question.allowsMultiple, values.count > 1 { return nil }
                guard values.allSatisfy({ map[$0] != nil }) else { return nil }
                pickedWire = values.map { map[$0]! }
                otherText = explicitOther
            } else if question.allowsMultiple {
                let prefix = values.dropLast()
                guard prefix.allSatisfy({ map[$0] != nil }), let last = values.last else { return nil }
                if let lastWire = map[last], !prefix.contains(last) {
                    pickedWire = prefix.map { map[$0]! } + [lastWire]
                    otherText = nil
                } else if otherKey != nil {
                    pickedWire = prefix.map { map[$0]! }
                    otherText = last
                } else {
                    return nil
                }
            } else {
                if values.count == 1 {
                    if let wire = map[values[0]] {
                        pickedWire = [wire]
                        otherText = nil
                    } else if otherKey != nil {
                        pickedWire = []
                        otherText = values[0]
                    } else {
                        return nil
                    }
                } else if values.count == 2, otherKey != nil, let wire = map[values[0]] {
                    pickedWire = [wire]
                    otherText = values[1]
                } else {
                    return nil
                }
            }
            if !pickedWire.isEmpty {
                content[question.id] = question.allowsMultiple
                    ? .array(pickedWire.map(JSONValue.string))
                    : .string(pickedWire[0])
            } else if required.contains(question.id) {
                return nil
            }
            if let otherKey, let otherText, !otherText.isEmpty {
                content[otherKey] = .string(otherText)
            }
        }
        return ["action": "accept", "content": .object(content)]
    }
}
