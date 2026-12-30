import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if !os(Windows)
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
#endif

nonisolated func sendResponsesMessage(
    modelInfo: AIModelInfoValue.ResponsesInfo,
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
    try validateResponsesParameters(
        prediction: prediction,
        n: n,
        user: user,
        pathLabel: "Responses"
    )

    let priorBindings = MessageContentBlocks.aggregatedFileBindings(from: messages)
    let offload = try await offloadVisionMediaIfNeeded(
        messages: messages,
        baseURL: modelInfo.baseURL,
        modelID: modelInfo.modelID,
        bearerToken: modelInfo.token,
        wireAPI: .responses,
        priorBindings: priorBindings,
        extraHeaders: extraHeaders
    )

    let prepared = try makeResponsesURLRequest(
        config: ResponsesRequestConfig(
            modelID: modelInfo.modelID,
            baseURL: try APIBaseURL.parse(modelInfo.baseURL),
            resolvedBasePath: APIBaseURL.configuredPath(of: modelInfo.baseURL),
            providerName: "openai-responses",
            defaultHeaders: modelInfo.defaultHeaders
        ),
        messages: offload.messages,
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
        extraHeaders: extraHeaders,
        fileBindings: offload.fileBindings
    )

    return try await executeResponsesStream(
        preparedRequest: prepared,
        action: action
    )
}

nonisolated func executeResponsesStream(
    preparedRequest: PreparedResponsesRequest,
    action: @escaping @Sendable (OpenAIChatStreamResult) async throws -> Void
) async throws -> OpenAIChatResult {
    try await withNetworkPathGuard {
        #if !os(Windows)
        try await executeResponsesStreamWithHTTPClient(
            preparedRequest: preparedRequest,
            action: action
        )
        #else
        try await executeResponsesStreamWithURLSession(
            preparedRequest: preparedRequest,
            action: action
        )
        #endif
    }
}

#if !os(Windows)

private nonisolated func executeResponsesStreamWithHTTPClient(
    preparedRequest: PreparedResponsesRequest,
    action: @escaping @Sendable (OpenAIChatStreamResult) async throws -> Void
) async throws -> OpenAIChatResult {
    let request = try makeHTTPClientRequest(from: preparedRequest.urlRequest)
    let actorHelper = OpenAISendMessageValueHelper()
    let response = try await executeHTTPClientWithRetry(request)

    guard (200...299).contains(Int(response.status.code)) else {
        let responseBody = try await responsesBodyString(from: response.body)
        if isCodexProviderName(preparedRequest.metadata.providerName) {
            throw codexHTTPError(body: responseBody, status: Int(response.status.code),
                requestID: ProviderResponseNormalizer.requestID(from: response.headers))
        }
        throw mapModelHTTPError(
            message: responseBody,
            code: Int(response.status.code),
            requestID: ProviderResponseNormalizer.requestID(from: response.headers)
        )
    }

    var lastSendTime = Date().timeIntervalSince1970
    var state = ResponsesStreamState()
    var metadata = preparedRequest.metadata.withRequestID(
        ProviderResponseNormalizer.requestID(from: response.headers)
    )
    let codexTurnState = preparedRequest.codexTurnState(
        received: response.headers.first(name: "x-codex-turn-state")
    )

    for try await part in response.body {
        try Task.checkCancellation()
        try await processResponsesSSEBytes(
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

    try await processResponsesSSEBytes(
        Data(),
        actorHelper: actorHelper,
        state: &state,
        metadata: &metadata,
        finalize: true
    )

    if isCodexProviderName(metadata.providerName), !state.receivedCompleted {
        throw OpenAIError.streamingError("Codex stream ended without response.completed")
    }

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
            responses: ResponsesMessageContext(outputItems: state.outputItems),
            codexSessionID: preparedRequest.codexSessionID,
            codexTurnState: codexTurnState,
            codexTurnScope: codexTurnState == nil ? nil : preparedRequest.codexTurnScope
        )
    )
}

private nonisolated func makeHTTPClientRequest(from urlRequest: URLRequest) throws -> HTTPClientRequest {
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

private nonisolated func responsesCollectBodyData(
    from body: HTTPClientResponse.Body?
) async throws -> Data {
    guard let body else { return Data() }
    let buffer = try await body.collect(upTo: openAIResponseBodyLimit)
    guard let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) else {
        return Data()
    }
    return Data(bytes)
}

private nonisolated func responsesBodyString(
    from body: HTTPClientResponse.Body?
) async throws -> String {
    let data = try await responsesCollectBodyData(from: body)
    return String(data: data, encoding: .utf8) ?? "无法解析响应内容（非UTF-8）"
}

#endif
