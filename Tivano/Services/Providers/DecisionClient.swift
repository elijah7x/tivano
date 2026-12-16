import Foundation

/// HTTP client for decision-model providers across Google Decisions, OpenRouter Decisions,
/// TypeSafe System One, and OpenAI Decisions wire formats.
enum DecisionClient {
    private nonisolated static let maxInFlightRequests = 4

    private nonisolated static let gate = ConcurrencyGate(limit: maxInFlightRequests)
    private nonisolated static let activeTasks = ActiveRequestRegistry()

    /// Immediately cancels all queued and in-flight decision requests (e.g. when the user disables Experimental).
    nonisolated static func cancelInFlight() {
        activeTasks.cancelAll()
        Task {
            await gate.cancelAllWaiters()
        }
    }

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    nonisolated static func buildURLRequest(
        runtime: DecisionResolvedRuntimeConfig,
        inputs: [DecisionInputPart],
        questions: [DecisionNamedQuestion],
        timeout: TimeInterval = 10
    ) throws -> URLRequest {
        let modelID = runtime.config.resolvedModelID
        let apiKey = runtime.apiKey.trimmed
        if modelID.isEmpty || (runtime.config.provider != .custom && apiKey.isEmpty) {
            throw DecisionFailure.unconfigured
        }
        guard let endpointURL = runtime.config.resolvedEndpointURL else {
            throw DecisionFailure.invalidEndpoint
        }

        var request = URLRequest(url: endpointURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let wireFormat = runtime.config.effectiveWireFormat
        let body: JSONValue

        switch wireFormat {
        case .googleDecisions:
            if !apiKey.isEmpty {
                let host = endpointURL.host?.lowercased() ?? ""
                if host.contains("aiplatform") || apiKey.hasPrefix("ya29.") {
                    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                } else {
                    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
                }
            }
            body = buildGoogleDecisionsBody(modelID: modelID, inputs: inputs, questions: questions)

        case .typeSafeSystemOne:
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            let built = buildTypeSafeBody(modelID: modelID, inputs: inputs, questions: questions)
            if built.hasImages {
                request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
            }
            if built.stateLength > 100_000 {
                request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Long-Context")
            }
            body = built.body

        case .openAIDecisions:
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            body = buildOpenAIDecisionsBody(modelID: modelID, inputs: inputs, questions: questions)

        case .openRouterDecisions:
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            body = buildOpenRouterDecisionsBody(modelID: modelID, inputs: inputs, questions: questions)
        }

        request.httpBody = body.data()
        return request
    }

    nonisolated static func parseResponse(
        wireFormat: DecisionWireFormat,
        data: Data,
        statusCode: Int,
        questionOrder: [String],
        latencyMs: Int
    ) throws -> DecisionResponse {
        let json = JSONValue.parse(data)

        guard (200..<300).contains(statusCode) else {
            let message = extractHTTPErrorMessage(wireFormat: wireFormat, json: json, rawData: data)
            throw DecisionFailure.http(statusCode, message)
        }

        guard let json else {
            throw DecisionFailure.invalidResponse("Response body is not valid JSON.")
        }

        switch wireFormat {
        case .googleDecisions:
            if let blockReason = json["prompt_feedback"]?["block_reason"]?.string?.trimmed.nilIfEmpty
                ?? json["promptFeedback"]?["blockReason"]?.string?.trimmed.nilIfEmpty {
                let normalized = blockReason.uppercased()
                if normalized != "BLOCK_REASON_UNSPECIFIED" && normalized != "NONE" {
                    throw DecisionFailure.blocked(blockReason)
                }
            }
            if json["answers"] == nil, json["error"] != nil {
                let message = extractHTTPErrorMessage(wireFormat: wireFormat, json: json, rawData: data)
                throw DecisionFailure.http(statusCode, message)
            }
            guard let rawAnswers = json["answers"]?.object else {
                throw DecisionFailure.invalidResponse("Missing answers object in Google Decisions response.")
            }
            let answers = try parseAnswersMap(rawAnswers)
            let usage = json["usage"]
            return DecisionResponse(
                model: json["model"]?.string ?? json["model_version"]?.string ?? "",
                answers: answers,
                inputTokens: usage?["total_input_tokens"]?.int ?? usage?["input_tokens"]?.int ?? usage?["prompt_tokens"]?.int,
                outputTokens: usage?["total_output_tokens"]?.int ?? usage?["output_tokens"]?.int ?? usage?["completion_tokens"]?.int,
                latencyMs: latencyMs
            )

        case .typeSafeSystemOne:
            guard let rawAnswers = json["answers"]?.object else {
                throw DecisionFailure.invalidResponse("Missing answers object in TypeSafe System One response.")
            }
            let answers = try parseAnswersMap(rawAnswers)
            let usage = json["usage"]
            return DecisionResponse(
                model: json["model"]?.string ?? "",
                answers: answers,
                inputTokens: usage?["input_tokens"]?.int ?? usage?["total_input_tokens"]?.int,
                outputTokens: usage?["output_tokens"]?.int ?? usage?["total_output_tokens"]?.int,
                latencyMs: latencyMs
            )

        case .openAIDecisions:
            if json["answers"] == nil, json["error"] != nil {
                let message = extractHTTPErrorMessage(wireFormat: wireFormat, json: json, rawData: data)
                throw DecisionFailure.http(statusCode, message)
            }
            let answers: [String: DecisionAnswer]
            if let rawArray = json["answers"]?.array {
                answers = try parseOpenAIAnswersArray(rawArray, questionOrder: questionOrder)
            } else if let rawMap = json["answers"]?.object {
                answers = try parseAnswersMap(rawMap)
            } else {
                throw DecisionFailure.invalidResponse("Missing answers array in OpenAI Decisions response.")
            }
            let usage = json["usage"]
            return DecisionResponse(
                model: json["model"]?.string ?? "",
                answers: answers,
                inputTokens: usage?["input_tokens"]?.int ?? usage?["prompt_tokens"]?.int ?? usage?["total_input_tokens"]?.int,
                outputTokens: usage?["output_tokens"]?.int ?? usage?["completion_tokens"]?.int ?? usage?["total_output_tokens"]?.int,
                latencyMs: latencyMs
            )

        case .openRouterDecisions:
            if json["answers"] == nil, json["error"] != nil {
                let message = extractHTTPErrorMessage(wireFormat: wireFormat, json: json, rawData: data)
                throw DecisionFailure.http(statusCode, message)
            }
            guard let rawAnswers = json["answers"]?.object else {
                throw DecisionFailure.invalidResponse("Missing answers object in OpenRouter Decisions response.")
            }
            let answers = try parseAnswersMap(rawAnswers)
            let usage = json["usage"]
            return DecisionResponse(
                model: json["model"]?.string ?? "",
                answers: answers,
                inputTokens: usage?["input_tokens"]?.int ?? usage?["prompt_tokens"]?.int ?? usage?["total_input_tokens"]?.int,
                outputTokens: usage?["output_tokens"]?.int ?? usage?["completion_tokens"]?.int ?? usage?["total_output_tokens"]?.int,
                latencyMs: latencyMs
            )
        }
    }

    nonisolated static func ask(
        runtime: DecisionResolvedRuntimeConfig,
        inputs: [DecisionInputPart],
        questions: [DecisionNamedQuestion],
        timeout: TimeInterval = 10
    ) async throws -> DecisionResponse {
        guard !CaptureRun.isIsolated else {
            throw DecisionFailure.captureIsolated
        }

        let request = try buildURLRequest(
            runtime: runtime,
            inputs: inputs,
            questions: questions,
            timeout: timeout
        )
        let questionOrder = questions.map(\.id)
        let wireFormat = runtime.config.effectiveWireFormat

        return try await withConcurrencyPermit {
            let start = ContinuousClock.now
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await performDataRequest(request)
            } catch let error as CancellationError {
                throw error
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                throw DecisionFailure.network(SecretMask.masked(error.localizedDescription))
            }

            let elapsed = ContinuousClock.now - start
            let latencyMs = max(
                0,
                Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            )
            guard let http = response as? HTTPURLResponse else {
                throw DecisionFailure.invalidResponse("Expected HTTP response.")
            }
            return try parseResponse(
                wireFormat: wireFormat,
                data: data,
                statusCode: http.statusCode,
                questionOrder: questionOrder,
                latencyMs: latencyMs
            )
        }
    }

    nonisolated static func verifyConnection(
        runtime: DecisionResolvedRuntimeConfig
    ) async -> Result<Int, DecisionFailure> {
        guard !CaptureRun.isIsolated else {
            return .failure(.captureIsolated)
        }
        do {
            let response = try await ask(
                runtime: runtime,
                inputs: [.text("Health check: 2 + 2 = 4.")],
                questions: [
                    DecisionNamedQuestion(
                        id: "ping",
                        question: .noul(
                            instructions: "Is the arithmetic statement '2 + 2 = 4' true?",
                            trueDescription: "Yes, the equation is mathematically true.",
                            falseDescription: "No, the equation is mathematically false."
                        )
                    )
                ],
                timeout: 15
            )
            guard response.answers["ping"] != nil else {
                return .failure(.invalidResponse("Verification response did not include the ping answer."))
            }
            return .success(response.latencyMs)
        } catch let failure as DecisionFailure {
            return .failure(failure)
        } catch {
            return .failure(.network(SecretMask.masked(error.localizedDescription)))
        }
    }

    // MARK: - Request Builders

    private nonisolated static func buildGoogleDecisionsBody(
        modelID: String,
        inputs: [DecisionInputPart],
        questions: [DecisionNamedQuestion]
    ) -> JSONValue {
        let encodedInputs: [JSONValue] = inputs.map { part in
            switch part {
            case .text(let text):
                return .object([
                    "type": "text",
                    "text": .string(SecretMask.masked(text)),
                ])
            case .media(let media):
                switch media {
                case .image(let mimeType, let base64, let resolution):
                    var item: [String: JSONValue] = [
                        "type": "image",
                        "data": .string(base64),
                        "mime_type": .string(mimeType),
                    ]
                    if let resolution = resolution?.trimmed.nilIfEmpty {
                        item["resolution"] = .string(resolution)
                    }
                    return .object(item)
                case .video(let mimeType, let base64, let resolution):
                    var item: [String: JSONValue] = [
                        "type": "video",
                        "data": .string(base64),
                        "mime_type": .string(mimeType),
                    ]
                    if let resolution = resolution?.trimmed.nilIfEmpty {
                        item["resolution"] = .string(resolution)
                    }
                    return .object(item)
                case .document(let mimeType, let base64):
                    return .object([
                        "type": "document",
                        "data": .string(base64),
                        "mime_type": .string(mimeType),
                    ])
                }
            }
        }

        var encodedQuestions: [String: JSONValue] = [:]
        encodedQuestions.reserveCapacity(questions.count)
        for named in questions {
            switch named.question {
            case .noul(let instructions, let trueDescription, let falseDescription):
                var q: [String: JSONValue] = [
                    "type": "noul",
                    "instructions": .string(SecretMask.masked(instructions)),
                ]
                var criteria: [String: JSONValue] = [:]
                if let trueDescription = trueDescription?.trimmed.nilIfEmpty {
                    criteria["true_description"] = .string(SecretMask.masked(trueDescription))
                }
                if let falseDescription = falseDescription?.trimmed.nilIfEmpty {
                    criteria["false_description"] = .string(SecretMask.masked(falseDescription))
                }
                if !criteria.isEmpty {
                    q["criteria"] = .object(criteria)
                }
                encodedQuestions[named.id] = .object(q)

            case .choice(let instructions, let options):
                var criteria: [String: JSONValue] = [:]
                criteria.reserveCapacity(options.count)
                for option in options {
                    criteria[option.key] = .string(SecretMask.masked(option.description))
                }
                encodedQuestions[named.id] = .object([
                    "type": "choice",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "criteria": .object(criteria),
                ])

            case .score(let instructions, let levels):
                encodedQuestions[named.id] = .object([
                    "type": "score",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "criteria": .array(levels.map { .string(SecretMask.masked($0)) }),
                ])
            }
        }

        return .object([
            "model": .string(modelID),
            "input": .array(encodedInputs),
            "questions": .object(encodedQuestions),
        ])
    }

    private nonisolated static func buildTypeSafeBody(
        modelID: String,
        inputs: [DecisionInputPart],
        questions: [DecisionNamedQuestion]
    ) -> (body: JSONValue, hasImages: Bool, stateLength: Int) {
        var textChunks: [String] = []
        var assets: [String: JSONValue] = [:]
        var imageCount = 0

        for part in inputs {
            switch part {
            case .text(let text):
                textChunks.append(SecretMask.masked(text))
            case .media(let media):
                if case .image(let mimeType, let base64, _) = media {
                    imageCount += 1
                    let key = "img_\(imageCount)"
                    let lowerMime = mimeType.lowercased()
                    let format = (lowerMime.contains("jpeg") || lowerMime.contains("jpg")) ? "jpeg" : "png"
                    assets[key] = .object([
                        "type": "image",
                        "format": .string(format),
                        "data_base64": .string(base64),
                    ])
                }
            }
        }

        let state = textChunks.joined(separator: "\n\n")

        var encodedQuestions: [String: JSONValue] = [:]
        encodedQuestions.reserveCapacity(questions.count)
        for named in questions {
            switch named.question {
            case .noul(let instructions, let trueDescription, let falseDescription):
                var q: [String: JSONValue] = [
                    "type": "noul",
                    "instructions": .string(SecretMask.masked(instructions)),
                ]
                var criteria: [String: JSONValue] = [:]
                if let trueDescription = trueDescription?.trimmed.nilIfEmpty {
                    criteria["true"] = .string(SecretMask.masked(trueDescription))
                }
                if let falseDescription = falseDescription?.trimmed.nilIfEmpty {
                    criteria["false"] = .string(SecretMask.masked(falseDescription))
                }
                if !criteria.isEmpty {
                    q["criteria"] = .object(criteria)
                }
                encodedQuestions[named.id] = .object(q)

            case .choice(let instructions, let options):
                var criteria: [String: JSONValue] = [:]
                criteria.reserveCapacity(options.count)
                for option in options {
                    criteria[option.key] = .string(SecretMask.masked(option.description))
                }
                encodedQuestions[named.id] = .object([
                    "type": "choice",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "criteria": .object(criteria),
                ])

            case .score(let instructions, let levels):
                let cappedLevels = Array(levels.prefix(10))
                encodedQuestions[named.id] = .object([
                    "type": "score",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "criteria": .array(cappedLevels.map { .string(SecretMask.masked($0)) }),
                ])
            }
        }

        var root: [String: JSONValue] = [
            "model": .string(modelID),
            "state": .string(state),
            "questions": .object(encodedQuestions),
        ]
        if !assets.isEmpty {
            root["assets"] = .object(assets)
        }
        return (.object(root), !assets.isEmpty, state.count)
    }

    private nonisolated static func buildOpenAIDecisionsBody(
        modelID: String,
        inputs: [DecisionInputPart],
        questions: [DecisionNamedQuestion]
    ) -> JSONValue {
        var contentParts: [JSONValue] = []
        contentParts.reserveCapacity(inputs.count)
        for part in inputs {
            switch part {
            case .text(let text):
                contentParts.append(.object([
                    "type": "input_text",
                    "text": .string(SecretMask.masked(text)),
                ]))
            case .media(let media):
                if case .image(let mimeType, let base64, let resolution) = media {
                    let detail = resolution?.trimmed.nilIfEmpty ?? "low"
                    contentParts.append(.object([
                        "type": "input_image",
                        "image_url": .string("data:\(mimeType);base64,\(base64)"),
                        "detail": .string(detail),
                    ]))
                }
            }
        }

        let encodedQuestions: [JSONValue] = questions.map { named in
            switch named.question {
            case .noul(let instructions, let trueDescription, let falseDescription):
                var q: [String: JSONValue] = [
                    "name": .string(named.id),
                    "type": "predicate",
                    "instructions": .string(SecretMask.masked(instructions)),
                ]
                if let trueDescription = trueDescription?.trimmed.nilIfEmpty {
                    q["true_description"] = .string(SecretMask.masked(trueDescription))
                }
                if let falseDescription = falseDescription?.trimmed.nilIfEmpty {
                    q["false_description"] = .string(SecretMask.masked(falseDescription))
                }
                return .object(q)

            case .choice(let instructions, let options):
                let choices: [JSONValue] = options.map { option in
                    .object([
                        "value": .string(option.key),
                        "description": .string(SecretMask.masked(option.description)),
                    ])
                }
                return .object([
                    "name": .string(named.id),
                    "type": "choice",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "choices": .array(choices),
                ])

            case .score(let instructions, let levels):
                let encodedLevels: [JSONValue] = levels.enumerated().map { index, description in
                    .object([
                        "label": .string(String(index)),
                        "description": .string(SecretMask.masked(description)),
                    ])
                }
                return .object([
                    "name": .string(named.id),
                    "type": "score",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "levels": .array(encodedLevels),
                ])
            }
        }

        return .object([
            "model": .string(modelID),
            "input": .array([
                .object([
                    "role": "user",
                    "content": .array(contentParts),
                ])
            ]),
            "questions": .array(encodedQuestions),
        ])
    }

    private nonisolated static func buildOpenRouterDecisionsBody(
        modelID: String,
        inputs: [DecisionInputPart],
        questions: [DecisionNamedQuestion]
    ) -> JSONValue {
        let hasImage = inputs.contains { part in
            if case .media(.image) = part { return true }
            return false
        }

        let stateValue: JSONValue
        if hasImage {
            var stateParts: [JSONValue] = []
            stateParts.reserveCapacity(inputs.count)
            for part in inputs {
                switch part {
                case .text(let text):
                    stateParts.append(.string(SecretMask.masked(text)))
                case .media(let media):
                    if case .image(let mimeType, let base64, _) = media {
                        stateParts.append(.object([
                            "type": "image_url",
                            "image_url": .object([
                                "url": .string("data:\(mimeType);base64,\(base64)"),
                            ]),
                        ]))
                    }
                }
            }
            stateValue = .array(stateParts)
        } else {
            let textChunks: [String] = inputs.compactMap { part in
                guard case .text(let text) = part else { return nil }
                return SecretMask.masked(text)
            }
            stateValue = .string(textChunks.joined(separator: "\n\n"))
        }

        var encodedQuestions: [String: JSONValue] = [:]
        encodedQuestions.reserveCapacity(questions.count)
        for named in questions {
            switch named.question {
            case .noul(let instructions, let trueDescription, let falseDescription):
                var q: [String: JSONValue] = [
                    "type": "noul",
                    "instructions": .string(SecretMask.masked(instructions)),
                ]
                var criteria: [String: JSONValue] = [:]
                if let trueDescription = trueDescription?.trimmed.nilIfEmpty {
                    criteria["true"] = .string(SecretMask.masked(trueDescription))
                }
                if let falseDescription = falseDescription?.trimmed.nilIfEmpty {
                    criteria["false"] = .string(SecretMask.masked(falseDescription))
                }
                if !criteria.isEmpty {
                    q["criteria"] = .object(criteria)
                }
                encodedQuestions[named.id] = .object(q)

            case .choice(let instructions, let options):
                var criteria: [String: JSONValue] = [:]
                criteria.reserveCapacity(options.count)
                for option in options {
                    criteria[option.key] = .string(SecretMask.masked(option.description))
                }
                encodedQuestions[named.id] = .object([
                    "type": "choice",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "criteria": .object(criteria),
                ])

            case .score(let instructions, let levels):
                encodedQuestions[named.id] = .object([
                    "type": "score",
                    "instructions": .string(SecretMask.masked(instructions)),
                    "criteria": .array(levels.map { .string(SecretMask.masked($0)) }),
                ])
            }
        }

        return .object([
            "model": .string(modelID),
            "state": stateValue,
            "questions": .object(encodedQuestions),
        ])
    }

    // MARK: - Response Parsing

    private nonisolated static func parseAnswersMap(
        _ rawAnswers: [String: JSONValue]
    ) throws -> [String: DecisionAnswer] {
        var result: [String: DecisionAnswer] = [:]
        result.reserveCapacity(rawAnswers.count)
        for (key, value) in rawAnswers {
            result[key] = try parseSingleAnswer(value, key: key)
        }
        return result
    }

    private nonisolated static func parseOpenAIAnswersArray(
        _ rawArray: [JSONValue],
        questionOrder: [String]
    ) throws -> [String: DecisionAnswer] {
        var result: [String: DecisionAnswer] = [:]
        result.reserveCapacity(rawArray.count)
        for (index, item) in rawArray.enumerated() {
            let key = item["name"]?.string?.trimmed.nilIfEmpty
                ?? (questionOrder.indices.contains(index) ? questionOrder[index] : String(index))
            result[key] = try parseSingleAnswer(item, key: key)
        }
        return result
    }

    private nonisolated static func parseSingleAnswer(
        _ value: JSONValue,
        key: String
    ) throws -> DecisionAnswer {
        if let string = value.string?.lowercased(), string == "refusal" {
            return .refusal
        }
        guard let object = value.object else {
            throw DecisionFailure.invalidResponse("Answer '\(key)' is not an object.")
        }

        let type = object["type"]?.string?.lowercased()
        if type == "refusal"
            || object["refusal"]?.bool == true
            || (object["refusal"]?.string?.trimmed.isEmpty == false)
            || object["refused"]?.bool == true
            || object["status"]?.string?.lowercased() == "refusal" {
            return .refusal
        }

        // Predicate / Noul (supports Google/TypeSafe/OpenRouter "noul", OpenAI flat "probability", and nested predicate.probability)
        if type == "noul" || type == "predicate" || object["noul"]?.double != nil || object["predicate"]?.object != nil {
            let predicateObject = object["predicate"]?.object
            guard let probability = object["noul"]?.double
                ?? predicateObject?["probability"]?.double
                ?? object["probability"]?.double,
                  probability.isFinite else {
                throw DecisionFailure.invalidResponse("Missing probability for noul/predicate answer '\(key)'.")
            }
            let rawConfidence = predicateObject?["confidence"]?.double ?? object["confidence"]?.double
            let confidence = (rawConfidence?.isFinite == true) ? rawConfidence! : max(probability, 1.0 - probability)
            return .noul(probability: probability, confidence: confidence)
        }

        // Choice (supports flat choice string/bool, nested choice object, and object or array probabilities)
        if type == "choice" || object["choice"] != nil {
            let choiceObject = object["choice"]?.object
            let selected = object["choice"]?.string
                ?? object["choice"]?.bool.map { $0 ? "true" : "false" }
                ?? choiceObject?["value"]?.string
                ?? choiceObject?["choice"]?.string
                ?? object["value"]?.string
                ?? object["answer"]?.string
            guard let selected else {
                throw DecisionFailure.invalidResponse("Missing choice value for answer '\(key)'.")
            }
            let probabilities = parseProbabilities(
                object["probabilities"] ?? choiceObject?["probabilities"],
                primaryKeyFields: ["value", "choice", "key", "label"]
            )
            let rawConfidence = object["confidence"]?.double ?? choiceObject?["confidence"]?.double
            let confidence: Double
            if let rawConfidence, rawConfidence.isFinite {
                confidence = rawConfidence
            } else if let selectedProbability = probabilities[selected] {
                confidence = selectedProbability
            } else {
                confidence = probabilities.values.max() ?? 0.0
            }
            return .choice(choice: selected, confidence: confidence, probabilities: probabilities)
        }

        // Score (supports flat score number, nested score object, and object or array probabilities)
        if type == "score" || object["score"] != nil {
            let scoreObject = object["score"]?.object
            guard let score = object["score"]?.double
                ?? scoreObject?["score"]?.double
                ?? scoreObject?["value"]?.double,
                  score.isFinite else {
                throw DecisionFailure.invalidResponse("Missing numeric score for answer '\(key)'.")
            }
            let probabilities = parseProbabilities(
                object["probabilities"] ?? scoreObject?["probabilities"],
                primaryKeyFields: ["label", "level", "value", "key"]
            )
            let rawConfidence = object["confidence"]?.double ?? scoreObject?["confidence"]?.double
            let confidence: Double
            if let rawConfidence, rawConfidence.isFinite {
                confidence = rawConfidence
            } else {
                confidence = probabilities.values.max() ?? 0.0
            }
            return .score(score: score, confidence: confidence, probabilities: probabilities)
        }

        // Structural fallback when type is omitted and only probability is provided.
        if let probability = object["probability"]?.double, probability.isFinite {
            let rawConfidence = object["confidence"]?.double
            let confidence = (rawConfidence?.isFinite == true) ? rawConfidence! : max(probability, 1.0 - probability)
            return .noul(probability: probability, confidence: confidence)
        }

        throw DecisionFailure.invalidResponse("Unrecognized answer shape for '\(key)'.")
    }

    private nonisolated static func parseProbabilities(
        _ value: JSONValue?,
        primaryKeyFields: [String]
    ) -> [String: Double] {
        guard let value else { return [:] }
        if let object = value.object {
            var map: [String: Double] = [:]
            map.reserveCapacity(object.count)
            for (k, v) in object {
                if let p = v.double, p.isFinite {
                    map[k] = p
                }
            }
            return map
        }
        if let array = value.array {
            var map: [String: Double] = [:]
            map.reserveCapacity(array.count)
            for (index, entry) in array.enumerated() {
                if let p = entry.double, p.isFinite {
                    map[String(index)] = p
                } else if let obj = entry.object,
                          let p = obj["probability"]?.double ?? obj["prob"]?.double,
                          p.isFinite {
                    let key = primaryKeyFields.compactMap { field -> String? in
                        if let str = obj[field]?.string?.trimmed.nilIfEmpty { return str }
                        if let intVal = obj[field]?.int { return String(intVal) }
                        return nil
                    }.first ?? String(index)
                    map[key] = p
                }
            }
            return map
        }
        return [:]
    }

    private nonisolated static func extractHTTPErrorMessage(
        wireFormat: DecisionWireFormat,
        json: JSONValue?,
        rawData: Data
    ) -> String {
        if let json {
            if wireFormat == .typeSafeSystemOne, let detail = json["detail"] {
                if let text = detail.string?.trimmed.nilIfEmpty {
                    return SecretMask.masked(text)
                }
                if let items = detail.array, !items.isEmpty {
                    let parts: [String] = items.compactMap { item in
                        if let text = item.string?.trimmed.nilIfEmpty { return text }
                        guard let obj = item.object else { return nil }
                        let msg = obj["msg"]?.string?.trimmed.nilIfEmpty
                            ?? obj["message"]?.string?.trimmed.nilIfEmpty
                        let loc = (obj["loc"]?.array ?? [])
                            .compactMap { $0.string ?? $0.int.map(String.init) }
                            .joined(separator: ".")
                        switch (loc.nilIfEmpty, msg) {
                        case let (l?, m?): return "\(l): \(m)"
                        case let (nil, m?): return m
                        case let (l?, nil): return l
                        case (nil, nil): return nil
                        }
                    }
                    if !parts.isEmpty {
                        return SecretMask.masked(parts.joined(separator: "; "))
                    }
                }
            }

            if let error = json["error"] {
                if let text = error.string?.trimmed.nilIfEmpty {
                    return SecretMask.masked(text)
                }
                if let obj = error.object {
                    let message = obj["message"]?.string?.trimmed.nilIfEmpty
                    let codeString = obj["status"]?.string?.trimmed.nilIfEmpty
                        ?? obj["code"]?.string?.trimmed.nilIfEmpty
                        ?? obj["code"]?.int.map(String.init)
                    switch (codeString, message) {
                    case let (code?, msg?) where !msg.contains(code):
                        return SecretMask.masked("\(code): \(msg)")
                    case let (_, msg?):
                        return SecretMask.masked(msg)
                    case let (code?, nil):
                        return SecretMask.masked(code)
                    case (nil, nil):
                        break
                    }
                }
            }

            if let message = json["message"]?.string?.trimmed.nilIfEmpty {
                return SecretMask.masked(message)
            }
        }

        let raw = String(decoding: rawData, as: UTF8.self).trimmed
        if !raw.isEmpty {
            let preview = raw.count > 400 ? String(raw.prefix(400)) + "…" : raw
            return SecretMask.masked(preview)
        }
        return "Request failed."
    }

    private nonisolated static func performDataRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    activeTasks.remove(requestID)
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: DecisionFailure.invalidResponse("Empty network response."))
                    }
                }
                activeTasks.insert(task, for: requestID)
                if Task.isCancelled {
                    activeTasks.cancel(requestID)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            activeTasks.cancel(requestID)
        }
    }

    // MARK: - Concurrency Gate

    private nonisolated static func withConcurrencyPermit<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        try await gate.acquire()
        do {
            let result = try await operation()
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }
}

private actor ConcurrencyGate {
    private let limit: Int
    private var inFlight = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if inFlight < limit {
            inFlight += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if inFlight < limit {
                    inFlight += 1
                    continuation.resume()
                } else {
                    waiters.append((id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: id)
            }
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            inFlight = max(0, inFlight - 1)
        }
    }

    func cancelAllWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

private final class ActiveRequestRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: URLSessionDataTask] = [:]

    func insert(_ task: URLSessionDataTask, for id: UUID) {
        lock.lock()
        tasks[id] = task
        lock.unlock()
    }

    func remove(_ id: UUID) {
        lock.lock()
        tasks.removeValue(forKey: id)
        lock.unlock()
    }

    func cancel(_ id: UUID) {
        lock.lock()
        let task = tasks.removeValue(forKey: id)
        lock.unlock()
        task?.cancel()
    }

    func cancelAll() {
        lock.lock()
        let current = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for task in current {
            task.cancel()
        }
    }
}
