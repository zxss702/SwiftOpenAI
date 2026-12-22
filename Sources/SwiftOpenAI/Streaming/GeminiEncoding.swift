import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct PreparedGeminiRequest: Sendable {
    let urlRequest: URLRequest
    let metadata: ChatResponseMetadata
    let fileBindings: [String: FileBinding]
}

nonisolated func validateGeminiParameters(
    prediction: ChatQuery.PredictedOutputConfig?,
    n: Int?,
    frequencyPenalty: Double?,
    presencePenalty: Double?,
    user: String?,
    responseFormat: ChatQuery.ResponseFormat?
) throws {
    if prediction != nil {
        throw OpenAIError.providerUnsupported("Gemini 路径暂不支持 prediction 参数")
    }
    if let n, n != 1 {
        throw OpenAIError.providerUnsupported("Gemini 路径暂不支持 n != 1")
    }
    if frequencyPenalty != nil {
        throw OpenAIError.providerUnsupported("Gemini 路径暂不支持 frequencyPenalty 参数")
    }
    if presencePenalty != nil {
        throw OpenAIError.providerUnsupported("Gemini 路径暂不支持 presencePenalty 参数")
    }
    if user != nil {
        throw OpenAIError.providerUnsupported("Gemini 路径暂不支持 user 参数")
    }
    if responseFormat != nil {
        throw OpenAIError.providerUnsupported("Gemini 路径暂不支持 responseFormat 参数，请使用 extraBody")
    }
}

/// Gemini: 空 path → `/v1beta/models/{model}:generateContent`；已含 `:generateContent` 则保留；否则追加。
nonisolated func makeGeminiURL(baseURL: String, modelID: String, stream: Bool) throws -> URL {
    let method = stream ? "streamGenerateContent" : "generateContent"
    let base = try APIBaseURL.parse(baseURL)
    var components = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
    var path = APIBaseURL.normalize(components.path)
    if path.hasSuffix(":generateContent") || path.hasSuffix(":streamGenerateContent") {
        // already complete
    } else {
        let encodedModel = modelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? modelID
        path += "/v1beta/models/\(encodedModel):\(method)"
    }
    components.path = path
    if stream {
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "alt", value: "sse")]
    }
    guard let url = components.url else {
        throw OpenAIError.invalidURL
    }
    return url
}

nonisolated func makeGeminiURLRequest(
    modelInfo: AIModelInfoValue.GeminiInfo,
    messages: [ChatQuery.ChatCompletionMessageParam],
    maxCompletionTokens: Int?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?,
    extraHeaders: [String: String]?,
    stream: Bool,
    fileBindings: [String: FileBinding] = [:],
    cacheTransport: @escaping GeminiCacheTransport = { try await openAIHTTPData(for: $0) }
) async throws -> PreparedGeminiRequest {
    let url = try makeGeminiURL(baseURL: modelInfo.baseURL, modelID: modelInfo.modelID, stream: stream)
    var body = try await makeGeminiRequestBody(
        modelID: modelInfo.modelID,
        messages: messages,
        maxCompletionTokens: maxCompletionTokens,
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
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
    request.setValue(OpenAIConfiguration.defaultUserAgent, forHTTPHeaderField: "User-Agent")

    for (key, value) in extraHeaders ?? [:] {
        request.setValue(value, forHTTPHeaderField: key)
    }
    for (key, value) in modelInfo.defaultHeaders where !value.isEmpty {
        request.setValue(value, forHTTPHeaderField: key)
    }

    try await applyGeminiPromptCache(to: &body, request: request, transport: cacheTransport)
    request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

    return PreparedGeminiRequest(
        urlRequest: request,
        metadata: ChatResponseMetadata(
            providerName: "gemini",
            requestID: nil,
            resolvedModel: modelInfo.modelID,
            resolvedBasePath: APIBaseURL.configuredPath(of: modelInfo.baseURL)
        ),
        fileBindings: fileBindings
    )
}

nonisolated func makeGeminiRequestBody(
    modelID: String,
    messages: [ChatQuery.ChatCompletionMessageParam],
    maxCompletionTokens: Int?,
    stop: ChatQuery.Stop?,
    temperature: Double?,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam?,
    tools: [ChatQuery.ChatCompletionToolParam]?,
    topP: Double?,
    thinkLevel: Double?,
    extraBody: [String: AnyCodableValue]?,
    baseURL: String? = nil
) async throws -> [String: Any] {
    let host = baseURL.flatMap { APIBaseURL.host(of: $0) } ?? ""
    let family = ProviderFamilyResolver.resolve(host: host)
    let capability = MultimediaCapabilityResolver.resolve(
        family: family,
        wireAPI: .gemini,
        model: modelID
    )
    let prepared = try await prepareGeminiPrompt(messages, capability: capability)
    var body: [String: Any] = [
        "contents": prepared.contents
    ]

    if let system = prepared.systemInstruction {
        body["systemInstruction"] = ["parts": [["text": system]]]
    }

    var generationConfig: [String: Any] = [:]
    if let temperature {
        generationConfig["temperature"] = temperature
    }
    if let topP {
        generationConfig["topP"] = topP
    }
    if let maxCompletionTokens {
        generationConfig["maxOutputTokens"] = maxCompletionTokens
    }
    if let stop {
        generationConfig["stopSequences"] = encodeGeminiStop(stop)
    }
    if !generationConfig.isEmpty {
        body["generationConfig"] = generationConfig
    }

    if let tools, !tools.isEmpty {
        body["tools"] = [["functionDeclarations": tools.map(encodeGeminiTool)]]
        body["toolConfig"] = encodeGeminiToolConfig(toolChoice ?? .auto)
    }

    for (key, value) in extraBody ?? [:] {
        body[key] = value.anyValue
    }
    ReasoningCapability.resolve(model: modelID, family: family, wireAPI: .gemini)
        .apply(to: &body, ratio: thinkLevel, wireAPI: .gemini)

    return body
}

private nonisolated func prepareGeminiPrompt(
    _ messages: [ChatQuery.ChatCompletionMessageParam],
    capability: MultimediaCapability
) async throws -> (systemInstruction: String?, contents: [[String: Any]]) {
    var systemParts: [String] = []
    var contents: [[String: Any]] = []
    var pendingToolResults: [[String: Any]] = []
    // functionResponse 必须带函数名；ToolMessageParam 只有 toolCallId，从 assistant toolCalls 反查。
    var toolNameByCallID: [String: String] = [:]

    func flushToolResults() {
        guard !pendingToolResults.isEmpty else { return }
        appendGeminiContent(&contents, role: "user", parts: pendingToolResults)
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
            let parts = try await encodeGeminiUserContent(userMessage.content, capability: capability)
            if !parts.isEmpty {
                appendGeminiContent(&contents, role: "user", parts: parts)
            }
        case .assistant(let assistantMessage):
            flushToolResults()
            for toolCall in assistantMessage.toolCalls ?? [] {
                toolNameByCallID[toolCall.id] = toolCall.function.name
            }
            let parts = encodeGeminiAssistantContent(assistantMessage)
            if !parts.isEmpty {
                appendGeminiContent(&contents, role: "model", parts: parts)
            }
        case .tool(let toolMessage):
            pendingToolResults.append([
                "functionResponse": [
                    "name": toolNameByCallID[toolMessage.toolCallId] ?? "",
                    "response": ["result": try encodeGeminiToolResultContent(toolMessage.content)]
                ] as [String: Any]
            ])
        }
    }
    flushToolResults()

    let system = systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n")
    return (system, contents)
}

/// Gemini 要求 user/model 严格交替，合并相邻同角色 parts。
private nonisolated func appendGeminiContent(
    _ contents: inout [[String: Any]],
    role: String,
    parts: [[String: Any]]
) {
    if var last = contents.last, (last["role"] as? String) == role {
        var lastParts = (last["parts"] as? [[String: Any]]) ?? []
        lastParts.append(contentsOf: parts)
        last["parts"] = lastParts
        contents[contents.count - 1] = last
        return
    }
    contents.append([
        "role": role,
        "parts": parts
    ])
}

private nonisolated func encodeGeminiUserContent(
    _ content: UserMessageParam.Content,
    capability: MultimediaCapability
) async throws -> [[String: Any]] {
    switch content {
    case .string(let text):
        return [["text": text]]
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
                encoded.append(["text": text.text])
            case .image(let image):
                if capability.supportsImage {
                    if let inline = try await encodeGeminiInlineData(
                        url: image.imageUrl.url,
                        defaultMimeType: "image/png"
                    ) {
                        keptSupportedMedia = true
                        encoded.append(inline)
                    } else {
                        hasUnsupportedImage = true
                    }
                } else {
                    hasUnsupportedImage = true
                }
            case .file:
                // Gemini 原生线路无 file_id 引用，按不支持图像处理
                hasUnsupportedImage = true
            case .video(let video):
                if capability.supportsVideo {
                    if let inline = try await encodeGeminiInlineData(
                        url: video.videoUrl.url,
                        defaultMimeType: "video/mp4"
                    ) {
                        keptSupportedMedia = true
                        encoded.append(inline)
                    } else {
                        hasUnsupportedVideo = true
                    }
                } else {
                    hasUnsupportedVideo = true
                }
            }
        }

        let finalized = finalizeMultimediaContentParts(
            encodedParts: encoded,
            texts: texts,
            hasUnsupportedImage: hasUnsupportedImage,
            hasUnsupportedVideo: hasUnsupportedVideo,
            keptSupportedMedia: keptSupportedMedia,
            forceArray: true
        )
        return (finalized as? [[String: Any]]) ?? []
    }
}

/// `data:` URL 直接内联；远程 URL 下载后内联（Gemini 原生不接受外部媒体 URL）。失败返回 nil。
private nonisolated func encodeGeminiInlineData(url: String, defaultMimeType: String) async throws -> [String: Any]? {
    if url.hasPrefix("data:"),
       let comma = url.firstIndex(of: ","),
       let mediaStart = url.firstIndex(of: ":") {
        let header = String(url[url.index(after: mediaStart)..<comma])
        let mimeType = header.split(separator: ";").first.map(String.init) ?? defaultMimeType
        let data = String(url[url.index(after: comma)...])
        return [
            "inlineData": [
                "mimeType": mimeType,
                "data": data
            ] as [String: Any]
        ]
    }
    guard let remote = URL(string: url), remote.scheme == "http" || remote.scheme == "https" else {
        return nil
    }
    var request = URLRequest(url: remote)
    request.timeoutInterval = openAIURLRequestTimeout
    request.setValue(OpenAIConfiguration.defaultUserAgent, forHTTPHeaderField: "User-Agent")
    let (data, response) = try await URLSession.shared.data(for: request)
    let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200...299).contains(httpStatus), !data.isEmpty else {
        return nil
    }
    let mimeType = (response as? HTTPURLResponse)?.mimeType ?? defaultMimeType
    return [
        "inlineData": [
            "mimeType": mimeType,
            "data": data.base64EncodedString()
        ] as [String: Any]
    ]
}

private nonisolated func encodeGeminiAssistantContent(
    _ assistant: AssistantMessageParam
) -> [[String: Any]] {
    var parts: [[String: Any]] = []
    if let text = assistant.content, !text.isEmpty {
        parts.append(["text": text])
    }
    for toolCall in assistant.toolCalls ?? [] {
        var part: [String: Any] = [
            "functionCall": [
                "name": toolCall.function.name,
                "args": parseGeminiJSONObject(from: toolCall.function.arguments)
            ] as [String: Any]
        ]
        if let signature = assistant.contentBlocks?.geminiToolThoughtSignatures?[toolCall.id] {
            part["thoughtSignature"] = signature
        }
        parts.append(part)
    }
    return parts
}

private nonisolated func encodeGeminiToolResultContent(
    _ content: ToolMessageParam.Content
) throws -> Any {
    switch content {
    case .textContent(let text):
        return text
    case .contentParts(let parts):
        return parts.compactMap { part -> String? in
            guard case .text(let text) = part else { return nil }
            return text.text
        }.joined(separator: "\n")
    }
}

private nonisolated func encodeGeminiTool(
    _ tool: ChatQuery.ChatCompletionToolParam
) -> [String: Any] {
    var declaration: [String: Any] = [
        "name": tool.function.name,
        "parameters": sanitizeGeminiSchema(
            tool.function.parameters?.toDictionary() ?? [
                "type": "object",
                "properties": [:] as [String: Any]
            ]
        )
    ]
    if let description = tool.function.description {
        declaration["description"] = description
    }
    return declaration
}

/// Gemini functionDeclarations 仅接受 OpenAPI 3.0 子集：
/// 剥除 `$schema` / `additionalProperties` / `definitions`，收窄非法 `"null"` type。
private nonisolated func sanitizeGeminiSchema(_ schema: Any) -> Any {
    if var dict = schema as? [String: Any] {
        dict.removeValue(forKey: "$schema")
        dict.removeValue(forKey: "additionalProperties")
        dict.removeValue(forKey: "definitions")
        if let type = dict["type"] as? String, type == "null" {
            dict.removeValue(forKey: "type")
        }
        if let type = dict["type"] as? [Any], type.contains(where: { ($0 as? String) == "null" }) {
            let remaining = type.filter { ($0 as? String) != "null" }
            if remaining.count == 1 {
                dict["type"] = remaining[0]
            } else if remaining.isEmpty {
                dict.removeValue(forKey: "type")
            } else {
                dict["type"] = remaining
            }
        }
        if let properties = dict["properties"] as? [String: Any] {
            dict["properties"] = properties.mapValues { sanitizeGeminiSchema($0) }
            if let required = dict["required"] as? [String] {
                let valid = required.filter { properties[$0] != nil }
                if valid.isEmpty {
                    dict.removeValue(forKey: "required")
                } else {
                    dict["required"] = valid
                }
            }
        }
        if let items = dict["items"] {
            dict["items"] = sanitizeGeminiSchema(items)
        }
        return dict
    }
    if let array = schema as? [Any] {
        return array.map { sanitizeGeminiSchema($0) }
    }
    return schema
}

private nonisolated func encodeGeminiToolConfig(
    _ toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam
) -> [String: Any] {
    let functionCallingConfig: [String: Any]
    switch toolChoice {
    case .none:
        functionCallingConfig = ["mode": "NONE"]
    case .auto:
        functionCallingConfig = ["mode": "AUTO"]
    case .required:
        functionCallingConfig = ["mode": "ANY"]
    case .function(let name):
        functionCallingConfig = [
            "mode": "ANY",
            "allowedFunctionNames": [name]
        ]
    }
    return ["functionCallingConfig": functionCallingConfig]
}

private nonisolated func encodeGeminiStop(_ stop: ChatQuery.Stop) -> [String] {
    switch stop {
    case .string(let string):
        return [string]
    case .array(let array):
        return array
    }
}

private nonisolated func parseGeminiJSONObject(from arguments: String) -> [String: Any] {
    let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let data = trimmed.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return object
}
