import Foundation

struct GeminiStreamState {
    var sseBuffer = SSEByteBuffer()
    var isComplete = false
    var usage: ChatStreamResult.Choice.UsageInfo?
    var toolThoughtSignatures: [String: String] = [:]
}

nonisolated func processGeminiSSEBytes(
    _ bytes: Data,
    actorHelper: OpenAISendMessageValueHelper,
    state: inout GeminiStreamState,
    metadata: inout ChatResponseMetadata,
    finalize: Bool = false
) async throws {
    state.sseBuffer.append(bytes)

    for line in state.sseBuffer.drainLines(finalize: finalize) {
        if state.isComplete { break }
        try await processGeminiSSELine(
            line,
            actorHelper: actorHelper,
            state: &state,
            metadata: &metadata
        )
    }
}

private nonisolated func processGeminiSSELine(
    _ line: String,
    actorHelper: OpenAISendMessageValueHelper,
    state: inout GeminiStreamState,
    metadata: inout ChatResponseMetadata
) async throws {
    guard !line.isEmpty, !line.hasPrefix(":") else { return }
    // Gemini SSE（alt=sse）只有 `data:` 载荷，每帧为一个部分 GenerateContentResponse。
    guard line.hasPrefix("data:") else { return }

    let dataString = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
    guard !dataString.isEmpty else { return }
    guard let data = dataString.data(using: .utf8) else { return }
    try await processGeminiResponseJSON(data, actorHelper: actorHelper, state: &state)
}

/// 处理一个（部分）GenerateContentResponse JSON；流式帧与同步响应共用。
nonisolated func processGeminiResponseJSON(
    _ data: Data,
    actorHelper: OpenAISendMessageValueHelper,
    state: inout GeminiStreamState
) async throws {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw OpenAIError.decodingError(
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Gemini 响应不是合法 JSON"))
        )
    }

    if let error = json["error"] as? [String: Any] {
        let message = (error["message"] as? String) ?? "Gemini 返回未知错误"
        let code = (error["code"] as? Int) ?? 200
        throw OpenAIError.invalidResponse(message, code: code)
    }

    if let candidates = json["candidates"] as? [[String: Any]] {
        for candidate in candidates {
            guard let content = candidate["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }
            for part in parts {
                if let functionCall = part["functionCall"] as? [String: Any] {
                    let name = (functionCall["name"] as? String) ?? ""
                    let arguments = functionCall["args"].map { AnyCodableValue.from($0) }
                    let argumentsJSON: String
                    if let arguments {
                        let encoded = try JSONEncoder().encode(arguments)
                        argumentsJSON = String(data: encoded, encoding: .utf8) ?? "{}"
                    } else {
                        argumentsJSON = "{}"
                    }
                    let existingCalls = await actorHelper.allToolCalls
                    let toolCallID = "call_\(existingCalls.count)"
                    if let signature = part["thoughtSignature"] as? String {
                        state.toolThoughtSignatures[toolCallID] = signature
                    }
                    await actorHelper.appendAllToolCalls(
                        .init(
                            index: existingCalls.count,
                            id: toolCallID,
                            type: "function",
                            function: .init(name: name, arguments: argumentsJSON)
                        )
                    )
                    continue
                }
                let text = (part["text"] as? String) ?? ""
                guard !text.isEmpty else { continue }
                if part["thought"] as? Bool == true {
                    await actorHelper.setText(thinkingText: text, text: "")
                } else {
                    await actorHelper.setText(thinkingText: "", text: text)
                }
            }
        }
    }

    if let usage = json["usageMetadata"] as? [String: Any] {
        state.usage = makeGeminiUsageInfo(from: usage, previous: state.usage)
        await actorHelper.setUsage(state.usage)
    }
}

nonisolated func makeGeminiUsageInfo(
    from usage: [String: Any],
    previous: ChatStreamResult.Choice.UsageInfo?
) -> ChatStreamResult.Choice.UsageInfo {
    let input = usage["promptTokenCount"] as? Int ?? previous?.promptTokens
    let output = usage["candidatesTokenCount"] as? Int ?? previous?.completionTokens
    let total = usage["totalTokenCount"] as? Int ?? {
        if let input, let output { return input + output }
        return previous?.totalTokens
    }()
    let reasoning = usage["thoughtsTokenCount"] as? Int ?? previous?.reasoningTokens
    return ChatStreamResult.Choice.UsageInfo(
        promptTokens: input,
        completionTokens: output,
        totalTokens: total,
        cachedTokens: usage["cachedContentTokenCount"] as? Int ?? previous?.cachedTokens,
        promptCacheHitTokens: usage["cachedContentTokenCount"] as? Int ?? previous?.promptCacheHitTokens,
        promptCacheMissTokens: previous?.promptCacheMissTokens,
        reasoningTokens: reasoning
    )
}
