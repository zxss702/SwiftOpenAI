import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ResponsesRequestConfig: Sendable {
    let modelID: String
    let baseURL: URL
    let resolvedBasePath: String
    let providerName: String
    let defaultHeaders: [String: String]
}

struct PreparedResponsesRequest: Sendable {
    let urlRequest: URLRequest
    let metadata: ChatResponseMetadata
    let fileBindings: [String: FileBinding]

    nonisolated var codexSessionID: String? {
        guard isCodexProviderName(metadata.providerName) else { return nil }
        return urlRequest.value(forHTTPHeaderField: "session-id")
    }

    nonisolated var codexTurnScope: String? {
        guard metadata.providerName == "openai-codex-cli" else { return nil }
        return codexRoutingScope(for: urlRequest, modelID: metadata.resolvedModel)
    }

    nonisolated func codexTurnState(received: String?) -> String? {
        guard codexTurnScope != nil else { return nil }
        // Keep the first server token unchanged throughout the tool turn.
        return urlRequest.value(forHTTPHeaderField: "x-codex-turn-state") ?? received
    }
}

nonisolated func isCodexProviderName(_ providerName: String) -> Bool {
    providerName == "openai-codex" || providerName == "openai-codex-cli"
}

private nonisolated func codexRoutingScope(for request: URLRequest, modelID: String) -> String? {
    guard let url = request.url, let sessionID = request.value(forHTTPHeaderField: "session-id") else { return nil }
    let account = request.value(forHTTPHeaderField: "ChatGPT-Account-ID") ?? ""
    return ContentBlocksCrypto.sha256Hex(of: Data("\(url.absoluteString)\n\(account)\n\(modelID)\n\(sessionID)".utf8))
}

nonisolated func validateResponsesParameters(
    prediction: ChatQuery.PredictedOutputConfig?,
    n: Int?,
    user: String?,
    pathLabel: String
) throws {
    if prediction != nil {
        throw OpenAIError.providerUnsupported("\(pathLabel) 路径暂不支持 prediction 参数")
    }
    if let n, n != 1 {
        throw OpenAIError.providerUnsupported("\(pathLabel) 路径暂不支持 n != 1")
    }
    if user != nil {
        throw OpenAIError.providerUnsupported("\(pathLabel) 路径暂不支持 user 参数")
    }
}

nonisolated func makeResponsesURLRequest(
    config: ResponsesRequestConfig,
    messages: [ChatQuery.ChatCompletionMessageParam],
    frequencyPenalty: Double?,
    maxCompletionTokens: Int?,
    parallelToolCalls: Bool?,
    presencePenalty: Double?,
    responseFormat: ChatQuery.ResponseFormat?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?,
    extraHeaders: [String: String]?,
    fileBindings: [String: FileBinding] = [:]
) throws -> PreparedResponsesRequest {
    let url = appendResponsesPath(to: config.baseURL)
    let body = try makeResponsesRequestBody(
        modelID: config.modelID,
        messages: messages,
        frequencyPenalty: frequencyPenalty,
        maxCompletionTokens: maxCompletionTokens,
        parallelToolCalls: parallelToolCalls,
        presencePenalty: presencePenalty,
        responseFormat: responseFormat,
        stop: stop,
        temperature: temperature,
        toolChoice: toolChoice,
        tools: tools,
        topP: topP,
        thinkLevel: thinkLevel,
        extraBody: extraBody,
        baseURL: config.baseURL.absoluteString,
        wireAPI: {
            switch config.providerName {
            case "openai-codex": return .codexResponses
            case "openai-codex-cli": return .codexCLI
            default: return .responses
            }
        }()
    )

    var request = URLRequest(url: url)
    request.timeoutInterval = openAIURLRequestTimeout
    request.httpMethod = "POST"
    let httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    try assertRequestBodyWithinDeepSeekLimitIfNeeded(
        body: httpBody,
        baseURL: config.baseURL.absoluteString
    )
    request.httpBody = httpBody
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue(OpenAIConfiguration.defaultUserAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(OpenAIConfiguration.defaultXTitle, forHTTPHeaderField: "X-Title")

    for (key, value) in extraHeaders ?? [:] {
        request.setValue(value, forHTTPHeaderField: key)
    }
    for (key, value) in config.defaultHeaders {
        request.setValue(value, forHTTPHeaderField: key)
    }
    if isCodexProviderName(config.providerName),
       request.value(forHTTPHeaderField: "session-id")?.isEmpty != false {
        let previousSessionID = messages.reversed().lazy.compactMap { message -> String? in
            guard case .assistant(let assistant) = message,
                  let sessionID = assistant.contentBlocks?.codexSessionID,
                  !sessionID.isEmpty else { return nil }
            return sessionID
        }.first
        request.setValue(previousSessionID ?? UUID().uuidString, forHTTPHeaderField: "session-id")
    }
    if config.providerName == "openai-codex-cli",
       request.value(forHTTPHeaderField: "x-codex-turn-state")?.isEmpty != false {
        let scope = codexRoutingScope(for: request, modelID: config.modelID)
        for message in messages.reversed() {
            if case .user = message { break }
            guard case .assistant(let assistant) = message else { continue }
            // A new user message or a completed assistant answer starts a new turn.
            guard !(assistant.toolCalls?.isEmpty ?? true),
                  let blocks = assistant.contentBlocks,
                  blocks.codexTurnScope == scope,
                  let state = blocks.codexTurnState, !state.isEmpty else { break }
            if let context = blocks.responses, context.inputItems(for: assistant) == nil { break }
            request.setValue(state, forHTTPHeaderField: "x-codex-turn-state")
            break
        }
    }
    return PreparedResponsesRequest(
        urlRequest: request,
        metadata: ChatResponseMetadata(
            providerName: config.providerName,
            requestID: nil,
            resolvedModel: config.modelID,
            resolvedBasePath: config.resolvedBasePath
        ),
        fileBindings: fileBindings
    )
}

nonisolated func makeResponsesRequestBody(
    modelID: String,
    messages: [ChatQuery.ChatCompletionMessageParam],
    frequencyPenalty: Double?,
    maxCompletionTokens: Int?,
    parallelToolCalls: Bool?,
    presencePenalty: Double?,
    responseFormat: ChatQuery.ResponseFormat?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?,
    baseURL: String? = nil,
    wireAPI: AIModelWireAPI = .responses
) throws -> [String: Any] {
    let host = baseURL.flatMap { APIBaseURL.host(of: $0) } ?? ""
    let family = ProviderFamilyResolver.resolve(host: host)
    let capability = MultimediaCapabilityResolver.resolve(
        family: family,
        wireAPI: wireAPI,
        model: modelID
    )

    var body: [String: Any] = [
        "model": modelID,
        "input": try encodeResponsesInputItems(messages, capability: capability, wireAPI: wireAPI),
        "stream": true,
        // Align with openai/codex ResponsesApiRequest: always store=false.
        "store": false,
        "parallel_tool_calls": parallelToolCalls ?? !(tools?.isEmpty ?? true)
    ]

    if let frequencyPenalty {
        body["frequency_penalty"] = frequencyPenalty
    }
    if let maxCompletionTokens {
        body["max_output_tokens"] = maxCompletionTokens
    }
    if let presencePenalty {
        body["presence_penalty"] = presencePenalty
    }
    if let stop {
        body["stop"] = try encodeResponsesStop(stop)
    }
    if let temperature {
        body["temperature"] = temperature
    }
    if let topP {
        body["top_p"] = topP
    }
    if let tools, !tools.isEmpty {
        body["tools"] = tools.map(encodeResponsesTool)
        body["tool_choice"] = encodeResponsesToolChoice(toolChoice ?? .auto)
    } else {
        body["tool_choice"] = encodeResponsesToolChoice(toolChoice ?? .none)
    }
    if let textControls = try encodeResponsesTextControls(responseFormat) {
        body["text"] = textControls
    }
    if wireAPI == .codexResponses || wireAPI == .codexCLI || family == .openai {
        body["include"] = ["reasoning.encrypted_content"]
    }
    for (key, value) in extraBody ?? [:] {
        body[key] = value.anyValue
    }
    if capability.usesVideoReference, let input = body["input"] as? [[String: Any]],
       input.contains(where: { item in
           let parts = item["content"] as? [[String: Any]]
           return item["role"] as? String == "user" && parts?.contains { $0["type"] as? String == "input_video_reference" } == true
       }) {
        var definitions = body["tools"] as? [[String: Any]] ?? []
        if !definitions.contains(where: { $0["type"] as? String == "video_read" }) {
            definitions.append(["type": "video_read", "execution": "server"])
        }
        body["tools"] = definitions
        if toolChoice == nil && extraBody?["tool_choice"] == nil {
            body["tool_choice"] = "auto"
        }
    }
    ReasoningCapability.resolve(model: modelID, family: family, wireAPI: wireAPI)
        .apply(to: &body, ratio: thinkLevel, wireAPI: wireAPI)
    if wireAPI == .codexResponses {
        // These constraints belong only to SIWC, never to ordinary Responses clients.
        for key in ["background", "conversation", "max_output_tokens", "max_tool_calls", "metadata",
                    "moderation", "multi_agent", "prompt", "prompt_cache_retention", "safety_identifier",
                    "temperature", "top_logprobs", "top_p", "truncation", "user", "previous_response_id",
                    "frequency_penalty", "presence_penalty", "stop"] {
            body.removeValue(forKey: key)
        }
        body["store"] = false
        body["stream"] = true
        guard var input = body["input"] as? [[String: Any]] else {
            throw OpenAIError.unsupportedParameterCombination("Codex input 必须是数组")
        }
        guard !input.contains(where: { $0["role"] as? String == "system" }) else {
            throw OpenAIError.unsupportedParameterCombination("Codex 请使用 developer 消息或 instructions")
        }
        if let rawTools = body["tools"] {
            guard let definitions = rawTools as? [[String: Any]] else {
                throw OpenAIError.unsupportedParameterCombination("Codex tools 必须是数组")
            }
            var local: [[String: Any]] = []
            var hosted: [[String: Any]] = []
            for definition in definitions {
                switch definition["type"] as? String {
                case "function": local.append(definition)
                case "web_search", "web_search_preview": hosted.append(definition)
                default: throw OpenAIError.providerUnsupported("Codex 不支持此工具类型")
                }
            }
            if !local.isEmpty {
                input.insert(["type": "additional_tools", "role": "developer", "tools": local], at: 0)
            }
            body["tools"] = hosted.isEmpty ? nil : hosted
        }
        body["input"] = input
    } else if wireAPI == .codexCLI {
        // ChatGPT backend (/backend-api/codex/responses) aligns with codex-rs ResponsesApiRequest:
        // standard top-level tools (never SIWC additional_tools), store=false, stream=true.
        for key in ["temperature", "top_p", "max_output_tokens",
                    "frequency_penalty", "presence_penalty", "stop"] {
            body.removeValue(forKey: key)
        }
        body["store"] = false
        body["stream"] = true
    }
    return body
}

/// Codex-compatible wrapper used by existing tests.
nonisolated func makeCodexResponsesRequestBody(
    modelInfo: AIModelInfoValue.CodexInfo,
    messages: [ChatQuery.ChatCompletionMessageParam],
    frequencyPenalty: Double?,
    maxCompletionTokens: Int?,
    parallelToolCalls: Bool?,
    presencePenalty: Double?,
    responseFormat: ChatQuery.ResponseFormat?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?
) throws -> [String: Any] {
    try makeResponsesRequestBody(
        modelID: modelInfo.modelID,
        messages: messages,
        frequencyPenalty: frequencyPenalty,
        maxCompletionTokens: maxCompletionTokens,
        parallelToolCalls: parallelToolCalls,
        presencePenalty: presencePenalty,
        responseFormat: responseFormat,
        stop: stop,
        temperature: temperature,
        toolChoice: toolChoice,
        tools: tools,
        topP: topP,
        thinkLevel: thinkLevel,
        extraBody: extraBody,
        baseURL: modelInfo.baseURL,
        wireAPI: .codexResponses
    )
}

nonisolated func appendResponsesPath(to baseURL: URL) -> URL {
    (try? APIBaseURL.appendResponses(to: baseURL.absoluteString)) ?? baseURL
}

nonisolated func encodeResponsesInputItems(
    _ messages: [ChatQuery.ChatCompletionMessageParam],
    capability: MultimediaCapability = .none,
    wireAPI: AIModelWireAPI = .responses
) throws -> [[String: Any]] {
    var pendingVideos: [[String: Any]] = []
    return try messages.enumerated().flatMap { index, message -> [[String: Any]] in
        switch message {
        case .system(let systemMessage):
            guard case .textContent(let text) = systemMessage.content, !text.isEmpty else {
                return []
            }
            return [[
                "type": "message",
                "role": (wireAPI == .codexResponses || wireAPI == .codexCLI) ? "developer" : "system",
                "content": [["type": "input_text", "text": text]]
            ]]

        case .reminder(let reminderMessage):
            guard case .textContent(let text) = reminderMessage.content, !text.isEmpty else {
                return []
            }
            return [[
                "type": "message",
                "role": (wireAPI == .codexResponses || wireAPI == .codexCLI) ? "developer" : "system",
                "content": [["type": "input_text", "text": text]]
            ]]

        case .user(let userMessage):
            return [[
                "type": "message",
                "role": "user",
                "content": try encodeResponsesUserContent(userMessage.content, capability: capability)
            ]]

        case .assistant(let assistantMessage):
            if let output = assistantMessage.contentBlocks?.responses?.inputItems(for: assistantMessage) {
                return output
            }
            var items: [[String: Any]] = []
            if let content = assistantMessage.content, !content.isEmpty {
                items.append([
                    "type": "message",
                    "role": "assistant",
                    "content": [["type": "output_text", "text": content]]
                ])
            }
            // Plain reasoning summaries cannot replace encrypted Responses reasoning items.
            // History without preserved output falls back to visible text and tool calls.
            for toolCall in assistantMessage.toolCalls ?? [] {
                items.append([
                    "type": "function_call",
                    "call_id": toolCall.id,
                    "name": toolCall.function.name,
                    "arguments": toolCall.function.arguments
                ])
            }
            return items

        case .tool(let toolMessage):
            var output = toolMessage.content
            if capability.usesVideoReference, case .contentParts(let parts) = output {
                var videos: [UserMessageParam.Content.ContentPart] = []
                let remaining = parts.filter { part in
                    guard case .video(let video) = part else { return true }
                    videos.append(.video(.init(videoUrl: .init(url: video.videoUrl.url, fps: video.videoUrl.fps))))
                    return false
                }
                if !videos.isEmpty {
                    output = remaining.isEmpty ? .textContent("Video attached separately.") : .contentParts(remaining)
                    let source = "Video from tool output \(toolMessage.toolCallId):"
                    videos.insert(.text(.init(text: source)), at: 0)
                    pendingVideos.append([
                        "type": "message",
                        "role": "user",
                        "content": try encodeResponsesUserContent(.contentParts(videos), capability: capability)
                    ])
                }
            }
            let item: [String: Any] = [
                "type": "function_call_output",
                "call_id": toolMessage.toolCallId,
                "output": try encodeResponsesToolOutput(output, capability: capability)
            ]
            // Keep parallel function outputs together before adding user video references.
            if index + 1 < messages.count, case .tool = messages[index + 1] { return [item] }
            defer { pendingVideos.removeAll() }
            return [item] + pendingVideos
        }
    }
}

private nonisolated func encodeResponsesUserContent(
    _ content: UserMessageParam.Content,
    capability: MultimediaCapability
) throws -> [[String: Any]] {
    switch content {
    case .string(let text):
        return [["type": "input_text", "text": text]]
    case .contentParts(let parts):
        var texts: [String] = []
        var encodedParts: [[String: Any]] = []
        var hasUnsupportedImage = false
        var hasUnsupportedVideo = false
        var keptSupportedMedia = false

        for part in parts {
            switch part {
            case .text(let text):
                texts.append(text.text)
                encodedParts.append(["type": "input_text", "text": text.text])
            case .image(let image):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encodedParts.append([
                        "type": "input_image",
                        "image_url": image.imageUrl.url,
                        "detail": image.imageUrl.detail.rawValue
                    ])
                } else {
                    hasUnsupportedImage = true
                }
            case .file(let file):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encodedParts.append([
                        "type": "input_image",
                        "file_id": file.fileId
                    ])
                } else {
                    hasUnsupportedImage = true
                }
            case .video(let video):
                if capability.usesVideoReference {
                    let id = video.videoUrl.url
                    guard id.hasPrefix("file-"), id.count > 5 else {
                        throw OpenAIError.unsupportedParameterCombination("GPT 视频需要 video data URL 或 OpenAI file- 文件 ID")
                    }
                    keptSupportedMedia = true
                    encodedParts.append(["type": "input_video_reference", "execution": "server", "file_id": id])
                } else if capability.supportsVideo {
                    keptSupportedMedia = true
                    encodedParts.append([
                        "type": "input_video",
                        "video_url": video.videoUrl.url
                    ])
                } else {
                    hasUnsupportedVideo = true
                }
            }
        }

        let finalized = finalizeMultimediaContentParts(
            encodedParts: encodedParts,
            texts: texts,
            hasUnsupportedImage: hasUnsupportedImage,
            hasUnsupportedVideo: hasUnsupportedVideo,
            keptSupportedMedia: keptSupportedMedia
        )
        if let parts = finalized as? [[String: Any]] {
            return parts.map { part in
                if part["type"] as? String == "text", let text = part["text"] {
                    return ["type": "input_text", "text": text]
                }
                return part
            }
        }
        if let plain = finalized as? String {
            return [["type": "input_text", "text": plain]]
        }
        return encodedParts
    }
}

private nonisolated func encodeResponsesToolOutput(
    _ content: ToolMessageParam.Content,
    capability: MultimediaCapability
) throws -> Any {
    switch content {
    case .textContent(let text):
        return text
    case .contentParts(let parts):
        var texts: [String] = []
        var encodedParts: [[String: Any]] = []
        var hasUnsupportedImage = false
        var hasUnsupportedVideo = false
        var keptSupportedMedia = false

        for part in parts {
            switch part {
            case .text(let text):
                texts.append(text.text)
                encodedParts.append([
                    "type": "input_text",
                    "text": text.text
                ])
            case .image(let image):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encodedParts.append([
                        "type": "input_image",
                        "image_url": image.imageUrl.url,
                        "detail": image.imageUrl.detail.rawValue
                    ])
                } else {
                    hasUnsupportedImage = true
                }
            case .file(let file):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encodedParts.append([
                        "type": "input_image",
                        "file_id": file.fileId
                    ])
                } else {
                    hasUnsupportedImage = true
                }
            case .video(let video):
                if capability.supportsVideo && !capability.usesVideoReference {
                    keptSupportedMedia = true
                    encodedParts.append([
                        "type": "input_video",
                        "video_url": video.videoUrl.url
                    ])
                } else {
                    hasUnsupportedVideo = true
                }
            }
        }

        return finalizeMultimediaContentParts(
            encodedParts: encodedParts,
            texts: texts,
            hasUnsupportedImage: hasUnsupportedImage,
            hasUnsupportedVideo: hasUnsupportedVideo,
            keptSupportedMedia: keptSupportedMedia
        )
    }
}

private nonisolated func encodeResponsesTool(
    _ tool: ChatQuery.ChatCompletionToolParam
) -> [String: Any] {
    var encoded: [String: Any] = [
        "type": tool.type,
        "name": tool.function.name
    ]
    if let description = tool.function.description {
        encoded["description"] = description
    }
    if let parameters = tool.function.parameters {
        encoded["parameters"] = parameters.toDictionary()
    }
    return encoded
}

private nonisolated func encodeResponsesToolChoice(
    _ toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam
) -> Any {
    switch toolChoice {
    case .none:
        return "none"
    case .auto:
        return "auto"
    case .required:
        return "required"
    case .function(let name):
        return [
            "type": "function",
            "name": name
        ]
    }
}

private nonisolated func encodeResponsesTextControls(
    _ responseFormat: ChatQuery.ResponseFormat?
) throws -> [String: Any]? {
    guard let responseFormat else { return nil }

    switch responseFormat.type {
    case "json_schema":
        guard let schema = responseFormat.jsonSchema else { return nil }
        var formatDict: [String: Any] = [
            "type": "json_schema",
            "name": schema.name,
            "strict": schema.strict ?? true
        ]
        if let schemaDict = schema.schema {
            formatDict["schema"] = schemaDict.toAnyDictionary()
        }
        return [
            "format": formatDict
        ]
    case "json_object":
        return [
            "format": [
                "type": "json_schema",
                "name": "json_object",
                "strict": false,
                "schema": [
                    "type": "object"
                ]
            ]
        ]
    default:
        return nil
    }
}

private nonisolated func encodeResponsesStop(_ stop: ChatQuery.Stop) throws -> Any {
    switch stop {
    case .string(let string):
        return string
    case .array(let array):
        return array
    }
}
