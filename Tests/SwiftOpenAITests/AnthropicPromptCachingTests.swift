import XCTest
@testable import SwiftOpenAI

final class AnthropicPromptCachingTests: XCTestCase {
    func testUnknownMessagesProviderUsesTopLevelCacheControl() throws {
        let body = try makeBody(baseURL: "https://messages.example.com/v1")

        XCTAssertEqual(body["cache_control"] as? [String: String], ["type": "ephemeral"])
        XCTAssertEqual(body["system"] as? String, "stable instructions")
    }

    func testBlockOnlyProvidersUseSystemBlockInsteadOfTopLevelCacheControl() throws {
        for baseURL in ["https://api.minimax.io/anthropic", "https://bedrock-runtime.us-east-1.amazonaws.com"] {
            let body = try makeBody(baseURL: baseURL)

            XCTAssertNil(body["cache_control"])
            let system = try XCTUnwrap(body["system"] as? [[String: Any]])
            XCTAssertEqual(system.count, 1)
            XCTAssertEqual(system.first?["type"] as? String, "text")
            XCTAssertEqual(system.first?["text"] as? String, "stable instructions")
            XCTAssertEqual(system.first?["cache_control"] as? [String: String], ["type": "ephemeral"])
        }
    }

    func testDeepSeekAndKimiDoNotInjectCacheControl() throws {
        for (baseURL, modelID) in [
            ("https://api.deepseek.com/anthropic", "deepseek-v4-pro"),
            ("https://api.kimi.com/coding", "kimi-k2")
        ] {
            let body = try makeBody(baseURL: baseURL, modelID: modelID)

            XCTAssertNil(body["cache_control"])
            XCTAssertEqual(body["system"] as? String, "stable instructions")
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.first?["content"] as? String, "latest question")
        }
    }

    func testBailianUsesModelSpecificCaching() throws {
        let blockBody = try makeBody(
            baseURL: "https://dashscope.aliyuncs.com/apps/anthropic",
            modelID: "qwen3.8-max"
        )
        XCTAssertNil(blockBody["cache_control"])
        let system = try XCTUnwrap(blockBody["system"] as? [[String: Any]])
        XCTAssertEqual(system.first?["cache_control"] as? [String: String], ["type": "ephemeral"])

        let workspace = "https://workspace-id.cn-beijing.maas.aliyuncs.com/apps/anthropic"
        let topLevelBody = try makeBody(baseURL: workspace, modelID: "qwen4-max")
        XCTAssertEqual(topLevelBody["cache_control"] as? [String: String], ["type": "ephemeral"])
        XCTAssertEqual(topLevelBody["system"] as? String, "stable instructions")

        let implicitBody = try makeBody(baseURL: workspace, modelID: "deepseek-v4.1-flash")
        XCTAssertNil(implicitBody["cache_control"])
        XCTAssertEqual(implicitBody["system"] as? String, "stable instructions")
    }

    func testPreservesCallerTopLevelCacheControl() throws {
        let body = try makeBody(extraBody: [
            "cache_control": .object(["type": .string("ephemeral"), "ttl": .string("1h")])
        ])

        XCTAssertEqual(body["cache_control"] as? [String: String], ["type": "ephemeral", "ttl": "1h"])
    }

    func testPreservesCallerBlockCacheControlWithoutAddingTopLevelControl() throws {
        let body = try makeBody(extraBody: [
            "system": .array([.object([
                "type": .string("text"),
                "text": .string("caller instructions"),
                "cache_control": .object(["type": .string("ephemeral"), "ttl": .string("1h")])
            ])])
        ])

        XCTAssertNil(body["cache_control"])
        let system = try XCTUnwrap(body["system"] as? [[String: Any]])
        XCTAssertEqual(system.count, 1)
        XCTAssertEqual(system.first?["text"] as? String, "caller instructions")
        XCTAssertEqual(system.first?["cache_control"] as? [String: String], ["type": "ephemeral", "ttl": "1h"])
    }

    private func makeBody(
        baseURL: String = "https://api.anthropic.com/v1",
        modelID: String = "claude-sonnet-4-5",
        extraBody: [String: AnyCodableValue]? = nil
    ) throws -> [String: Any] {
        try makeAnthropicRequestBody(
            modelID: modelID,
            messages: [.system("stable instructions"), .user("latest question")],
            maxCompletionTokens: nil,
            parallelToolCalls: nil,
            stop: nil,
            temperature: nil,
            toolChoice: nil,
            tools: nil,
            topP: nil,
            thinkLevel: nil,
            extraBody: extraBody,
            baseURL: baseURL
        )
    }
}
