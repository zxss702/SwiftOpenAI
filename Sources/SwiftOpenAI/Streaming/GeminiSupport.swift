import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if !os(Windows)
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
#endif

nonisolated func sendGeminiMessage(
    modelInfo: AIModelInfoValue.GeminiInfo,
    messages: [ChatQuery.ChatCompletionMessageParam],
    frequencyPenalty: Double? = nil,
    maxCompletionTokens: Int? = nil,
    n: Int? = nil,
    parallelToolCalls: Bool? = nil,
    prediction: ChatQuery.PredictedOutputConfig? = nil,
    presencePenalty: Double? = nil,
    responseFormat: ChatQuery.ResponseFormat? = nil,
    stop: ChatQuery.Stop? = nil,
    temperature: Double? = nil,
    toolChoice: ChatQuery.ChatCompletionFunctionCallOptionParam? = nil,
    tools: [ChatQuery.ChatCompletionToolParam]? = nil,
    topP: Double? = nil,
    user: String? = nil,
    thinkLevel: Double? = nil,
    extraBody: [String: AnyCodableValue]? = nil,
    extraHeaders: [String: String]? = nil,
    action: @escaping @Sendable (OpenAIChatStreamResult) async throws -> Void
) async throws -> OpenAIChatResult {
    try validateGeminiParameters(
        prediction: prediction,
        n: n,
        frequencyPenalty: frequencyPenalty,
        presencePenalty: presencePenalty,
        user: user,
        responseFormat: responseFormat
    )

    // Gemini 原生线路无文件旁路目标；远程媒体在编码阶段下载内联。
    let prepared = try await makeGeminiURLRequest(
        modelInfo: modelInfo,
        messages: messages,
        maxCompletionTokens: maxCompletionTokens,
        stop: stop,
        temperature: temperature,
        toolChoice: toolChoice,
        tools: tools,
        topP: topP,
        thinkLevel: thinkLevel,
        extraBody: extraBody,
        extraHeaders: extraHeaders,
        stream: true
    )

    return try await executeGeminiStream(
        preparedRequest: prepared,
        action: action
    )
}

nonisolated func executeGeminiStream(
    preparedRequest: PreparedGeminiRequest,
    action: @escaping @Sendable (OpenAIChatStreamResult) async throws -> Void
) async throws -> OpenAIChatResult {
    try await withNetworkPathGuard {
        #if !os(Windows)
        try await executeGeminiStreamWithHTTPClient(
            preparedRequest: preparedRequest,
            action: action
        )
        #else
        try await executeGeminiStreamWithURLSession(
            preparedRequest: preparedRequest,
            action: action
        )
        #endif
    }
}

#if !os(Windows)

private nonisolated func executeGeminiStreamWithHTTPClient(
    preparedRequest: PreparedGeminiRequest,
    action: @escaping @Sendable (OpenAIChatStreamResult) async throws -> Void
) async throws -> OpenAIChatResult {
    let request = try makeGeminiHTTPClientRequest(from: preparedRequest.urlRequest)
    let actorHelper = OpenAISendMessageValueHelper()
    let response = try await executeHTTPClientWithRetry(request)

    guard (200...299).contains(Int(response.status.code)) else {
        let responseBody = try await geminiBodyString(from: response.body)
        throw mapModelHTTPError(
            message: responseBody,
            code: Int(response.status.code),
            requestID: ProviderResponseNormalizer.requestID(from: response.headers)
        )
    }

    var lastSendTime = Date().timeIntervalSince1970
    var state = GeminiStreamState()
    var metadata = preparedRequest.metadata.withRequestID(
        ProviderResponseNormalizer.requestID(from: response.headers)
    )

    for try await part in response.body {
        try Task.checkCancellation()
        try await processGeminiSSEBytes(
            part.sseDataBytes,
            actorHelper: actorHelper,
            state: &state,
            metadata: &metadata
        )
        if state.isComplete {
            break
        }

        let currentTime = Date().timeIntervalSince1970
        if currentTime - lastSendTime >= 0.5, await actorHelper.hasPendingDelta() {
            let currentResult = await actorHelper.getResult()
            try await action(currentResult)
            lastSendTime = currentTime
        }
    }

    try await processGeminiSSEBytes(
        Data(),
        actorHelper: actorHelper,
        state: &state,
        metadata: &metadata,
        finalize: true
    )

    if await actorHelper.hasPendingDelta() {
        let finalStreamResult = await actorHelper.getResult()
        try await action(finalStreamResult)
    }

    return await OpenAIChatResult(
        fullThinkingText: actorHelper.fullThinkingText,
        fullText: actorHelper.fullText,
        allToolCalls: actorHelper.allToolCalls,
        usage: state.usage,
        providerName: metadata.providerName,
        requestID: metadata.requestID,
        resolvedModel: metadata.resolvedModel,
        resolvedBasePath: metadata.resolvedBasePath,
        contentBlocks: mergeContentBlocksForResult(
            anthropic: nil,
            fileBindings: preparedRequest.fileBindings,
            geminiToolThoughtSignatures: state.toolThoughtSignatures
        )
    )
}

private nonisolated func makeGeminiHTTPClientRequest(from urlRequest: URLRequest) throws -> HTTPClientRequest {
    guard let url = urlRequest.url else {
        throw OpenAIError.invalidURL
    }

    var request = HTTPClientRequest(url: url.absoluteString)
    request.method = .POST

    if let headers = urlRequest.allHTTPHeaderFields {
        for (name, value) in headers {
            request.headers.add(name: name, value: value)
        }
    }

    if let body = urlRequest.httpBody {
        request.body = .bytes(body)
    }

    return request
}

private nonisolated func geminiCollectBodyData(
    from body: HTTPClientResponse.Body?
) async throws -> Data {
    guard let body else { return Data() }
    let buffer = try await body.collect(upTo: openAIResponseBodyLimit)
    guard let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) else {
        return Data()
    }
    return Data(bytes)
}

private nonisolated func geminiBodyString(
    from body: HTTPClientResponse.Body?
) async throws -> String {
    let data = try await geminiCollectBodyData(from: body)
    return String(data: data, encoding: .utf8) ?? "无法解析响应内容（非UTF-8）"
}

#endif
