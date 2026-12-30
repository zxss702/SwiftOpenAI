import XCTest
@testable import SwiftOpenAI

final class CodexCLITests: XCTestCase {
    func testCodexCLIInfoHeadersAndFedRAMP() {
        let standard = AIModelInfoValue.codexCLI(
            .init(accessToken: "tok", accountID: "acct-123", modelID: "gpt-5.6-luna")
        )
        XCTAssertTrue(standard.isCodexCLI)
        XCTAssertFalse(standard.isCodex)
        XCTAssertEqual(standard.wireAPI, .codexCLI)
        XCTAssertEqual(standard.baseURL, "https://chatgpt.com/backend-api/codex")
        XCTAssertEqual(standard.codexCLIInfo?.defaultHeaders["Authorization"], "Bearer tok")
        XCTAssertEqual(standard.codexCLIInfo?.defaultHeaders["ChatGPT-Account-ID"], "acct-123")
        XCTAssertEqual(standard.codexCLIInfo?.defaultHeaders["originator"], "codex_cli_rs")
        XCTAssertEqual(
            standard.codexCLIInfo?.defaultHeaders["User-Agent"],
            AIModelInfoValue.CodexCLIInfo.defaultUserAgent
        )
        XCTAssertNil(standard.codexCLIInfo?.defaultHeaders["X-OpenAI-Fedramp"])

        let fedramp = AIModelInfoValue.CodexCLIInfo(
            accessToken: "tok",
            accountID: "acct-gov",
            baseURL: "https://gov.chatgpt.com/backend-api/codex",
            isFedRAMPAccount: true
        )
        XCTAssertEqual(fedramp.defaultHeaders["X-OpenAI-Fedramp"], "true")
        XCTAssertEqual(fedramp.baseURL, "https://gov.chatgpt.com/backend-api/codex")
    }

    func testCodexCLIRequestBodyKeepsTopLevelToolsWithoutSIWCAdditionalTools() throws {
        let body = try makeResponsesRequestBody(
            modelID: "gpt-5.6-luna",
            messages: [.system("rules"), .user("hello")],
            frequencyPenalty: 0.2,
            maxCompletionTokens: 512,
            parallelToolCalls: true,
            presencePenalty: 0.1,
            responseFormat: nil,
            stop: .string("STOP"),
            temperature: 0.7,
            toolChoice: .auto,
            tools: nil,
            topP: 0.9,
            thinkLevel: 0.5,
            extraBody: [
                "tools": .array([
                    .object([
                        "type": .string("function"),
                        "name": .string("read_file"),
                        "parameters": .object(["type": .string("object")])
                    ])
                ])
            ],
            baseURL: AIModelInfoValue.CodexCLIInfo.defaultBaseURL,
            wireAPI: .codexCLI
        )

        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertNil(body["temperature"])
        XCTAssertNil(body["top_p"])
        XCTAssertNil(body["max_output_tokens"])
        XCTAssertNil(body["frequency_penalty"])
        XCTAssertNil(body["presence_penalty"])
        XCTAssertNil(body["stop"])

        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.first?["role"] as? String, "developer")
        XCTAssertFalse(input.contains { ($0["type"] as? String) == "additional_tools" })

        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0]["type"] as? String, "function")
        XCTAssertEqual(tools[0]["name"] as? String, "read_file")
    }

    func testCodexCLISessionIDAndTurnStateAffinity() throws {
        let info = AIModelInfoValue.CodexCLIInfo(accessToken: "tok", accountID: "acct-1")
        let first = try prepare(info: info, messages: [.user("hi")])
        let sessionID = try XCTUnwrap(first.codexSessionID)
        let scope = try XCTUnwrap(first.codexTurnScope)
        XCTAssertEqual(first.urlRequest.url?.absoluteString, "https://chatgpt.com/backend-api/codex/responses")
        XCTAssertEqual(first.urlRequest.value(forHTTPHeaderField: "ChatGPT-Account-ID"), "acct-1")
        XCTAssertEqual(first.urlRequest.value(forHTTPHeaderField: "originator"), "codex_cli_rs")
        XCTAssertNil(first.urlRequest.value(forHTTPHeaderField: "x-codex-turn-state"))

        let turnState = try XCTUnwrap(first.codexTurnState(received: "turn-token-1"))
        XCTAssertEqual(turnState, "turn-token-1")

        let toolCall = AssistantMessageParam.ToolCallParam(
            id: "call_1",
            function: .init(name: "read_file", arguments: "{}")
        )
        let continuationMessages: [OpenAIMessage] = [
            .user("hi"),
            .assistant(
                "",
                toolCalls: [toolCall],
                contentBlocks: .init(
                    codexSessionID: sessionID,
                    codexTurnState: turnState,
                    codexTurnScope: scope
                )
            ),
            .tool("ok", toolCallId: "call_1")
        ]
        let continuation = try prepare(info: info, messages: continuationMessages)
        XCTAssertEqual(continuation.codexSessionID, sessionID)
        XCTAssertEqual(continuation.urlRequest.value(forHTTPHeaderField: "x-codex-turn-state"), "turn-token-1")

        // A new user turn clears x-codex-turn-state while preserving session-id.
        let nextTurn = try prepare(info: info, messages: continuationMessages + [.user("next")])
        XCTAssertEqual(nextTurn.codexSessionID, sessionID)
        XCTAssertNil(nextTurn.urlRequest.value(forHTTPHeaderField: "x-codex-turn-state"))

        // Switching account invalidates codexTurnScope so x-codex-turn-state is not leaked.
        let otherAccount = AIModelInfoValue.CodexCLIInfo(accessToken: "tok", accountID: "acct-2")
        let switched = try prepare(info: otherAccount, messages: continuationMessages)
        XCTAssertNil(switched.urlRequest.value(forHTTPHeaderField: "x-codex-turn-state"))
    }

    private func prepare(
        info: AIModelInfoValue.CodexCLIInfo,
        messages: [OpenAIMessage],
        headers: [String: String]? = nil
    ) throws -> PreparedResponsesRequest {
        try makeResponsesURLRequest(
            config: .init(
                modelID: info.modelID,
                baseURL: try XCTUnwrap(info.resolvedURL),
                resolvedBasePath: APIBaseURL.configuredPath(of: info.baseURL),
                providerName: "openai-codex-cli",
                defaultHeaders: info.defaultHeaders
            ),
            messages: messages,
            frequencyPenalty: nil,
            maxCompletionTokens: nil,
            parallelToolCalls: nil,
            presencePenalty: nil,
            responseFormat: nil,
            stop: nil,
            temperature: nil,
            toolChoice: nil,
            tools: nil,
            topP: nil,
            thinkLevel: nil,
            extraBody: nil,
            extraHeaders: headers
        )
    }
}
