import Foundation
import XCTest
@testable import SwiftOpenAI

final class GeminiSSETests: XCTestCase {
    func testToolThoughtSignaturesRoundTripThroughAssistantHistory() async throws {
        let helper = OpenAISendMessageValueHelper()
        var state = GeminiStreamState()
        var metadata = ChatResponseMetadata(
            providerName: "gemini",
            requestID: nil,
            resolvedModel: "gemini-3-flash-preview",
            resolvedBasePath: "/v1beta"
        )
        let signature = "AQID+/8="
        let parts: [[String: Any]] = [
            ["functionCall": ["name": "get_weather", "args": ["city": "Paris"]], "thoughtSignature": signature],
            ["functionCall": ["name": "get_weather", "args": ["city": "Tokyo"]]]
        ]
        let line = try TestFixtures.makeSSELine([
            "candidates": [["content": ["parts": parts]]]
        ])
        try await processGeminiSSEBytes(
            Data(line.utf8), actorHelper: helper, state: &state, metadata: &metadata, finalize: true
        )

        let calls = await helper.allToolCalls
        let toolCalls: [AssistantMessageParam.ToolCallParam] = try calls.map { call in
            let id = try XCTUnwrap(call.id)
            let name = try XCTUnwrap(call.function?.name)
            let arguments = try XCTUnwrap(call.function?.arguments)
            return .init(id: id, function: .init(name: name, arguments: arguments))
        }
        XCTAssertEqual(toolCalls.map(\.id), ["call_0", "call_1"])
        let blocks = try XCTUnwrap(mergeContentBlocksForResult(
            anthropic: nil, fileBindings: [:], geminiToolThoughtSignatures: state.toolThoughtSignatures
        ))
        let history: [ChatQuery.ChatCompletionMessageParam] = [
            .user("What is the weather in Paris and Tokyo?"),
            .assistant("", toolCalls: toolCalls, contentBlocks: blocks)
        ] + toolCalls.map { .tool("Sunny", toolCallId: $0.id) }
        let restoredHistory = try JSONDecoder().decode(
            [ChatQuery.ChatCompletionMessageParam].self, from: JSONEncoder().encode(history)
        )
        let body = try await makeGeminiRequestBody(
            modelID: "gemini-3-flash-preview",
            messages: restoredHistory,
            maxCompletionTokens: nil,
            stop: nil,
            temperature: nil,
            toolChoice: nil,
            tools: nil,
            topP: nil,
            thinkLevel: nil,
            extraBody: nil
        )
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.compactMap { $0["role"] as? String }, ["user", "model", "user"])
        let modelContent = try XCTUnwrap(contents.first { $0["role"] as? String == "model" })
        let modelParts = try XCTUnwrap(modelContent["parts"] as? [[String: Any]])
        XCTAssertEqual(modelParts.map { $0["thoughtSignature"] as? String }, [signature, nil])
        XCTAssertEqual(modelParts.compactMap { part in
            let call = part["functionCall"] as? [String: Any]
            return (call?["args"] as? [String: String])?["city"]
        }, ["Paris", "Tokyo"])
        let responseParts = try XCTUnwrap(contents.last?["parts"] as? [[String: Any]])
        XCTAssertEqual(responseParts.filter { $0["functionResponse"] != nil }.count, 2)
        XCTAssertTrue(responseParts.allSatisfy { $0["thoughtSignature"] == nil })
    }
}
