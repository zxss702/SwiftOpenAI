import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PreparedAnthropicRequest: Sendable {
    let urlRequest: URLRequest
    let metadata: ChatResponseMetadata
    let fileBindings: [String: FileBinding]
}

nonisolated func validateAnthropicParameters(
    prediction: ChatQuery.PredictedOutputConfig?,
    n: Int?,
    frequencyPenalty: Double?,
    presencePenalty: Double?,
    user: String?,
    responseFormat: ChatQuery.ResponseFormat?
) throws {
    if prediction != nil {
        throw OpenAIError.providerUnsupported("Anthropic 路径暂不支持 prediction 参数")
    }
    if let n, n != 1 {
        throw OpenAIError.providerUnsupported("Anthropic 路径暂不支持 n != 1")
    }
    if frequencyPenalty != nil {
        throw OpenAIError.providerUnsupported("Anthropic 路径暂不支持 frequencyPenalty 参数")
    }
    if presencePenalty != nil {
        throw OpenAIError.providerUnsupported("Anthropic 路径暂不支持 presencePenalty 参数")
    }
    if user != nil {
        throw OpenAIError.providerUnsupported("Anthropic 路径暂不支持 user 参数")
    }
    if responseFormat != nil {
        throw OpenAIError.providerUnsupported("Anthropic 路径暂不支持 responseFormat 参数，请使用 extraBody")
    }
}

nonisolated func makeAnthropicURLRequest(
    modelInfo: AIModelInfoValue.AnthropicInfo,
    messages: [ChatQuery.ChatCompletionMessageParam],
    maxCompletionTokens: Int?,
    parallelToolCalls: Bool?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?,
    extraHeaders: [String: String]?,
    fileBindings: [String: FileBinding] = [:]
) throws -> PreparedAnthropicRequest {
    let url = try APIBaseURL.appendMessages(to: modelInfo.baseURL)
    let body = try makeAnthropicRequestBody(
        modelID: modelInfo.modelID,
        messages: messages,
        maxCompletionTokens: maxCompletionTokens,
        parallelToolCalls: parallelToolCalls,
        stop: stop,
        temperature: temperature,
        toolChoice: toolChoice,
        tools: tools,
        topP: topP,
        thinkLevel: thinkLevel,
        extraBody: extraBody,
        baseURL: modelInfo.baseURL
    )

    var request = URLRequest(url: url)
    request.timeoutInterval = openAIURLRequestTimeout
    request.httpMethod = "POST"
    let httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    try assertRequestBodyWithinDeepSeekLimitIfNeeded(
        body: httpBody,
        baseURL: modelInfo.baseURL
    )
    request.httpBody = httpBody
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue(OpenAIConfiguration.defaultUserAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(OpenAIConfiguration.defaultXTitle, forHTTPHeaderField: "X-Title")

    for (key, value) in extraHeaders ?? [:] {
        request.setValue(value, forHTTPHeaderField: key)
    }
    for (key, value) in modelInfo.defaultHeaders {
        request.setValue(value, forHTTPHeaderField: key)
    }

    return PreparedAnthropicRequest(
        urlRequest: request,
        metadata: ChatResponseMetadata(
            providerName: "anthropic",
            requestID: nil,
            resolvedModel: modelInfo.modelID,
            resolvedBasePath: APIBaseURL.configuredPath(of: modelInfo.baseURL)
        ),
        fileBindings: fileBindings
    )
}

nonisolated func makeAnthropicRequestBody(
    modelID: String,
    messages: [ChatQuery.ChatCompletionMessageParam],
    maxCompletionTokens: Int?,
    parallelToolCalls: Bool?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?,
    baseURL: String? = nil
) throws -> [String: Any] {
    let host = baseURL.flatMap { APIBaseURL.host(of: $0) }?.lowercased() ?? ""
    let family = ProviderFamilyResolver.resolve(host: host)
    let capability = MultimediaCapabilityResolver.resolve(
        family: family,
        wireAPI: .anthropic,
        model: modelID
    )
    let prepared = try prepareAnthropicPrompt(messages, capability: capability)
    var body: [String: Any] = [
        "model": modelID,
        "messages": prepared.messages,
        "max_tokens": maxCompletionTokens ?? 4096,
        "stream": true
    ]

    if let system = prepared.system {
        body["system"] = system
    }
    if let temperature {
        body["temperature"] = temperature
    }
    if let topP {
        body["top_p"] = topP
    }
    if let stop {
        body["stop_sequences"] = encodeAnthropicStop(stop)
    }

    if let tools, !tools.isEmpty {
        body["tools"] = tools.map(encodeAnthropicTool)
        body["tool_choice"] = encodeAnthropicToolChoice(toolChoice ?? .auto,
                                                        disableParallelToolUse: parallelToolCalls == false)
    } else if let toolChoice {
        body["tool_choice"] = encodeAnthropicToolChoice(toolChoice,
                                                        disableParallelToolUse: parallelToolCalls == false)
    }
    for (key, value) in extraBody ?? [:] {
        body[key] = value.anyValue
    }
    let thinkingEnabled = ReasoningCapability.resolve(model: modelID, family: family, wireAPI: .anthropic)
        .apply(to: &body, ratio: thinkLevel, wireAPI: .anthropic)
    if thinkingEnabled, var choice = body["tool_choice"] as? [String: Any],
       let type = choice["type"] as? String, type == "any" || type == "tool" {
        choice["type"] = "auto"
        choice.removeValue(forKey: "name")
        body["tool_choice"] = choice
    }

    // DeepSeek and Kimi already write the cache without a marker.
    guard family != .deepseek, family != .moonshot, body["cache_control"] == nil else { return body }

    let system = body["system"] as? [[String: Any]] ?? []
    let tools = body["tools"] as? [[String: Any]] ?? []
    let messages = body["messages"] as? [[String: Any]] ?? []
    let hasExplicitBreakpoint = system.contains { $0["cache_control"] != nil }
        || tools.contains { $0["cache_control"] != nil }
        || messages.contains { message in
            (message["content"] as? [[String: Any]])?.contains { $0["cache_control"] != nil } == true
        }
    guard !hasExplicitBreakpoint else { return body }

    let cacheControl = ["type": "ephemeral"]
    let isBedrockRuntime = (host.hasPrefix("bedrock-runtime.") || host.hasPrefix("bedrock-runtime-fips."))
        && (host.hasSuffix(".amazonaws.com") || host.hasSuffix(".amazonaws.com.cn") || host.hasSuffix(".api.aws"))
    let path = baseURL.map(APIBaseURL.configuredPath(of:)) ?? ""
    let isDashScope = (family == .dashscope || host.hasSuffix(".maas.aliyuncs.com"))
        && (path == "/apps/anthropic" || path.hasPrefix("/apps/anthropic/"))
    var usesDashScopeBreakpoint = false
    if isDashScope {
        let model = body["model"] as? String ?? modelID
        switch model {
        case "qwen4-max", "qwen4-35b-a3b", "kimi-k3.1-pro", "kimi-k3":
            break
        case "qwen3.8-max", "qwen3.8-max-0902", "qwen3.7-max", "qwen3.7-max-2026-05-20", "qwen3.7-max-2026-06-08",
             "qwen3.8-2.4t-a95b", "qwen3.8-27b", "qwen3.7-plus", "qwen3.7-plus-2026-05-26", "qwen3.6-plus",
             "qwen3.5-plus", "qwen3.5-plus-2026-04-20", "qwen-plus", "qwen3.8-flash", "qwen3.7-flash",
             "qwen3.7-flash-2026-07-15", "qwen3.6-flash", "qwen3.5-flash", "qwen-flash", "qwen3-coder-flash",
             "qwen3-vl-plus", "qwen-plus-character", "qwen-doc-turbo", "kimi-k2.6", "kimi-k2.5", "kimi-k2.7-code", "glm-5.1":
            usesDashScopeBreakpoint = true
        default:
            // Some models are implicit-only; do not send an undocumented marker.
            return body
        }
    }
    guard family == .minimax || isBedrockRuntime || usesDashScopeBreakpoint else {
        body["cache_control"] = cacheControl
        return body
    }

    // Use a stable breakpoint for providers or models with only block-level control.
    if let text = body["system"] as? String, !text.isEmpty {
        body["system"] = [["type": "text", "text": text, "cache_control": cacheControl] as [String: Any]]
    } else if let index = system.lastIndex(where: { $0["type"] as? String == "text" }) {
        var blocks = system
        blocks[index]["cache_control"] = cacheControl
        body["system"] = blocks
    } else if !usesDashScopeBreakpoint, !tools.isEmpty {
        var blocks = tools
        blocks[blocks.count - 1]["cache_control"] = cacheControl
        body["tools"] = blocks
    } else {
        var markedMessages = messages
        for index in messages.indices where messages[index]["role"] as? String == "user" {
            let content = messages[index]["content"]
            if let text = content as? String, !text.isEmpty {
                markedMessages[index]["content"] = [["type": "text", "text": text, "cache_control": cacheControl] as [String: Any]]
            } else if var blocks = content as? [[String: Any]],
                      let blockIndex = blocks.lastIndex(where: { $0["type"] as? String == "text" }) {
                blocks[blockIndex]["cache_control"] = cacheControl
                markedMessages[index]["content"] = blocks
            } else {
                continue
            }
            body["messages"] = markedMessages
            break
        }
    }

    return body
}

nonisolated func appendMessagesPath(to baseURL: URL) -> URL {
    (try? APIBaseURL.appendMessages(to: baseURL.absoluteString)) ?? baseURL
}

private nonisolated func prepareAnthropicPrompt(
    _ messages: [ChatQuery.ChatCompletionMessageParam],
    capability: MultimediaCapability
) throws -> (system: String?, messages: [[String: Any]]) {
    var systemParts: [String] = []
    var encodedMessages: [[String: Any]] = []
    var pendingToolResults: [[String: Any]] = []

    func flushToolResults() {
        guard !pendingToolResults.isEmpty else { return }
        encodedMessages.append([
            "role": "user",
            "content": pendingToolResults
        ])
        pendingToolResults.removeAll(keepingCapacity: true)
    }

    for message in messages {
        switch message {
        case .system(let systemMessage):
            flushToolResults()
            guard case .textContent(let text) = systemMessage.content else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                systemParts.append(trimmed)
            }
        case .reminder(let reminderMessage):
            flushToolResults()
            guard case .textContent(let text) = reminderMessage.content else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                systemParts.append(trimmed)
            }
        case .user(let userMessage):
            flushToolResults()
            encodedMessages.append([
                "role": "user",
                "content": try encodeAnthropicUserContent(userMessage.content, capability: capability)
            ])
        case .assistant(let assistantMessage):
            flushToolResults()
            let content = try encodeAnthropicAssistantContent(assistantMessage)
            if !content.isEmpty {
                encodedMessages.append([
                    "role": "assistant",
                    "content": content
                ])
            }
        case .tool(let toolMessage):
            pendingToolResults.append([
                "type": "tool_result",
                "tool_use_id": toolMessage.toolCallId,
                "content": try encodeAnthropicToolResultContent(toolMessage.content, capability: capability)
            ])
        }
    }
    flushToolResults()

    let system = systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n")
    return (system, encodedMessages)
}

private nonisolated func encodeAnthropicUserContent(
    _ content: UserMessageParam.Content,
    capability: MultimediaCapability
) throws -> Any {
    switch content {
    case .string(let text):
        return text
    case .contentParts(let parts):
        var texts: [String] = []
        var encoded: [[String: Any]] = []
        var hasUnsupportedImage = false
        var hasUnsupportedVideo = false
        var keptSupportedMedia = false

        for part in parts {
            switch part {
            case .text(let text):
                texts.append(text.text)
                encoded.append(["type": "text", "text": text.text])
            case .image(let image):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encoded.append(try encodeAnthropicImage(url: image.imageUrl.url))
                } else {
                    hasUnsupportedImage = true
                }
            case .file(let file):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encoded.append([
                        "type": "image",
                        "source": [
                            "type": "file",
                            "file_id": file.fileId
                        ] as [String: Any]
                    ])
                } else {
                    hasUnsupportedImage = true
                }
            case .video(let video):
                if capability.supportsVideo {
                    keptSupportedMedia = true
                    encoded.append(try encodeAnthropicVideo(url: video.videoUrl.url))
                } else {
                    hasUnsupportedVideo = true
                }
            }
        }

        return finalizeMultimediaContentParts(
            encodedParts: encoded,
            texts: texts,
            hasUnsupportedImage: hasUnsupportedImage,
            hasUnsupportedVideo: hasUnsupportedVideo,
            keptSupportedMedia: keptSupportedMedia,
            forceArray: true
        )
    }
}

private nonisolated func encodeAnthropicAssistantContent(
    _ assistant: AssistantMessageParam
) throws -> [[String: Any]] {
    // Align with anthropic-sdk-python cookbook: echo preserved blocks verbatim.
    if let blocks = assistant.contentBlocks?.anthropic, !blocks.isEmpty {
        let echoed: [[String: Any]] = blocks.compactMap { block in
            let dict = block.toAnyDictionary()
            guard let type = dict["type"] as? String else { return nil }
            switch type {
            case "thinking", "redacted_thinking", "tool_use", "text":
                return dict
            default:
                return dict
            }
        }
        if !echoed.isEmpty {
            return echoed
        }
    }

    var content: [[String: Any]] = []
    if let text = assistant.content, !text.isEmpty {
        content.append(["type": "text", "text": text])
    }
    for toolCall in assistant.toolCalls ?? [] {
        content.append([
            "type": "tool_use",
            "id": toolCall.id,
            "name": toolCall.function.name,
            "input": parseJSONObject(from: toolCall.function.arguments)
        ])
    }
    return content
}

private nonisolated func encodeAnthropicToolResultContent(
    _ content: ToolMessageParam.Content,
    capability: MultimediaCapability
) throws -> Any {
    switch content {
    case .textContent(let text):
        return text
    case .contentParts(let parts):
        var texts: [String] = []
        var encoded: [[String: Any]] = []
        var hasUnsupportedImage = false
        var hasUnsupportedVideo = false
        var keptSupportedMedia = false

        for part in parts {
            switch part {
            case .text(let text):
                texts.append(text.text)
                encoded.append(["type": "text", "text": text.text])
            case .image(let image):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encoded.append(try encodeAnthropicImage(url: image.imageUrl.url))
                } else {
                    hasUnsupportedImage = true
                }
            case .file(let file):
                if capability.supportsImage {
                    keptSupportedMedia = true
                    encoded.append([
                        "type": "image",
                        "source": [
                            "type": "file",
                            "file_id": file.fileId
                        ] as [String: Any]
                    ])
                } else {
                    hasUnsupportedImage = true
                }
            case .video(let video):
                if capability.supportsVideo {
                    keptSupportedMedia = true
                    encoded.append(try encodeAnthropicVideo(url: video.videoUrl.url))
                } else {
                    hasUnsupportedVideo = true
                }
            }
        }

        return finalizeMultimediaContentParts(
            encodedParts: encoded,
            texts: texts,
            hasUnsupportedImage: hasUnsupportedImage,
            hasUnsupportedVideo: hasUnsupportedVideo,
            keptSupportedMedia: keptSupportedMedia,
            forceArray: true
        )
    }
}

private nonisolated func encodeAnthropicImage(url: String) throws -> [String: Any] {
    if url.hasPrefix("data:"),
       let comma = url.firstIndex(of: ","),
       let mediaStart = url.firstIndex(of: ":") {
        let header = String(url[url.index(after: mediaStart)..<comma])
        let mediaType = header.split(separator: ";").first.map(String.init) ?? "image/png"
        let data = String(url[url.index(after: comma)...])
        return [
            "type": "image",
            "source": [
                "type": "base64",
                "media_type": mediaType,
                "data": data
            ] as [String: Any]
        ]
    }
    return [
        "type": "image",
        "source": [
            "type": "url",
            "url": url
        ] as [String: Any]
    ]
}

private nonisolated func encodeAnthropicVideo(url: String) throws -> [String: Any] {
    if url.hasPrefix("data:"),
       let comma = url.firstIndex(of: ","),
       let mediaStart = url.firstIndex(of: ":") {
        let header = String(url[url.index(after: mediaStart)..<comma])
        let mediaType = header.split(separator: ";").first.map(String.init) ?? "video/mp4"
        let data = String(url[url.index(after: comma)...])
        return [
            "type": "video",
            "source": [
                "type": "base64",
                "media_type": mediaType == "video/quicktime" ? "video/mov" : mediaType,
                "data": data
            ] as [String: Any]
        ]
    }
    return [
        "type": "video",
        "source": [
            "type": "url",
            "url": url
        ] as [String: Any]
    ]
}

private nonisolated func encodeAnthropicTool(
    _ tool: ChatQuery.ChatCompletionToolParam
) -> [String: Any] {
    var encoded: [String: Any] = [
        "name": tool.function.name,
        "input_schema": tool.function.parameters?.toDictionary() ?? [
            "type": "object",
            "properties": [:] as [String: Any]
        ]
    ]
    if let description = tool.function.description {
        encoded["description"] = description
    }
    return encoded
}

private nonisolated func encodeAnthropicToolChoice(
    _ toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam,
    disableParallelToolUse: Bool
) -> Any {
    var encoded: [String: Any]
    switch toolChoice {
    case .none:
        encoded = ["type": "none"]
    case .auto:
        encoded = ["type": "auto"]
    case .required:
        encoded = ["type": "any"]
    case .function(let name):
        encoded = [
            "type": "tool",
            "name": name
        ]
    }
    if disableParallelToolUse, encoded["type"] as? String != "none" {
        encoded["disable_parallel_tool_use"] = true
    }
    return encoded
}

private nonisolated func encodeAnthropicStop(_ stop: ChatQuery.Stop) -> [String] {
    switch stop {
    case .string(let string):
        return [string]
    case .array(let array):
        return array
    }
}

private nonisolated func parseJSONObject(from arguments: String) -> [String: Any] {
    let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let data = trimmed.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return object
}
