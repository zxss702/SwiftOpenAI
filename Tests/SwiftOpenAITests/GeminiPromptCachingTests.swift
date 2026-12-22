import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftOpenAI

final class GeminiPromptCachingTests: XCTestCase {
    func testCreatesResourceAndReusesStablePrefixOnCompatibleEndpoint() async throws {
        let model = AIModelInfoValue.GeminiInfo(
            token: "gemini-key",
            baseURL: "https://native-gemini.example.com/gateway",
            modelID: "gemini-2.5-flash"
        )
        let instructions = String(repeating: "Stable prompt with reusable background information. ", count: 1024)
        let requests = CacheRequests()
        let cacheName = "cachedContents/stable-prefix"
        let cacheTransport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            await requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            let data = try JSONSerialization.data(withJSONObject: [
                "name": cacheName,
                "expireTime": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            ])
            return (data, response)
        }

        for question in ["First question", "Different question"] {
            let prepared = try await makeRequest(
                model: model,
                messages: [.system(instructions), .user(question)],
                stream: true,
                cacheTransport: cacheTransport
            )
            let generationBody = try TestFixtures.requestBody(from: prepared.urlRequest)
            XCTAssertEqual(prepared.urlRequest.url?.query, "alt=sse")
            XCTAssertEqual(generationBody["cachedContent"] as? String, cacheName)
            XCTAssertNil(generationBody["systemInstruction"])
            XCTAssertEqual((generationBody["generationConfig"] as? [String: Any])?["maxOutputTokens"] as? Int, 256)
            let contents = try XCTUnwrap(generationBody["contents"] as? [[String: Any]])
            XCTAssertEqual(contents.count, 1)
            XCTAssertEqual(contents.first?["role"] as? String, "user")
            XCTAssertEqual(contents.first?["parts"] as? [[String: String]], [["text": question]])
        }

        let cacheRequests = await requests.values
        XCTAssertEqual(cacheRequests.count, 1)
        let cacheRequest = try XCTUnwrap(cacheRequests.first)
        XCTAssertEqual(cacheRequest.httpMethod, "POST")
        XCTAssertEqual(cacheRequest.url?.absoluteString, "https://native-gemini.example.com/gateway/v1beta/cachedContents")
        XCTAssertEqual(cacheRequest.value(forHTTPHeaderField: "x-goog-api-key"), "gemini-key")
        let cacheBody = try TestFixtures.requestBody(from: cacheRequest)
        XCTAssertEqual(cacheBody["model"] as? String, "models/gemini-2.5-flash")
        let system = try XCTUnwrap(cacheBody["systemInstruction"] as? [String: Any])
        XCTAssertEqual(system["parts"] as? [[String: String]], [["text": instructions.trimmingCharacters(in: .whitespacesAndNewlines)]])
        XCTAssertNil(cacheBody["generationConfig"])
        XCTAssertNil(cacheBody["contents"])
    }

    func testRejectedCacheCreationKeepsUncachedGenerationBody() async throws {
        let model = AIModelInfoValue.GeminiInfo(token: "another-key")
        let instructions = String(repeating: "Stable instructions. ", count: 2048)
        let requests = CacheRequests()
        let prepared = try await makeRequest(model: model, messages: [.system(instructions), .user("hello")]) { request in
            await requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil))
            return (Data(#"{"error":{"message":"Cached content is below the minimum token count"}}"#.utf8), response)
        }

        let cacheRequests = await requests.values
        XCTAssertEqual(cacheRequests.map { $0.url?.absoluteString }, ["https://generativelanguage.googleapis.com/v1beta/cachedContents"])
        let body = try TestFixtures.requestBody(from: prepared.urlRequest)
        XCTAssertNil(body["cachedContent"])
        let system = try XCTUnwrap(body["systemInstruction"] as? [String: Any])
        XCTAssertEqual(system["parts"] as? [[String: String]], [["text": instructions.trimmingCharacters(in: .whitespacesAndNewlines)]])
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.first?["parts"] as? [[String: String]], [["text": "hello"]])
    }

    func testVertexCacheUsesProjectLocationAndPublisherModel() async throws {
        let projectPath = "/v1/projects/demo/locations/us-central1"
        let host = "https://us-central1-aiplatform.googleapis.com"
        let publisherModel = "/publishers/google/models/gemini-2.5-flash"
        let model = AIModelInfoValue.GeminiInfo(
            token: "vertex-key",
            baseURL: host + projectPath + publisherModel + ":generateContent"
        )
        let cacheName = "projects/demo/locations/us-central1/cachedContents/1234"
        let requests = CacheRequests()
        let prepared = try await makeRequest(
            model: model,
            messages: [.system("stable instructions"), .user("hello")],
            extraHeaders: ["Authorization": "Bearer vertex-token"]
        ) { request in
            await requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: ["name": cacheName]), response)
        }

        let cacheRequests = await requests.values
        XCTAssertEqual(cacheRequests.count, 1)
        let cacheRequest = try XCTUnwrap(cacheRequests.first)
        XCTAssertEqual(cacheRequest.url?.absoluteString, host + projectPath + "/cachedContents")
        XCTAssertEqual(cacheRequest.value(forHTTPHeaderField: "Authorization"), "Bearer vertex-token")
        let cacheBody = try TestFixtures.requestBody(from: cacheRequest)
        XCTAssertEqual(cacheBody["model"] as? String, "projects/demo/locations/us-central1" + publisherModel)
        let generationBody = try TestFixtures.requestBody(from: prepared.urlRequest)
        XCTAssertEqual(generationBody["cachedContent"] as? String, cacheName)
    }

    func testCallerProvidedCacheDoesNotTriggerCreation() async throws {
        let prepared = try await makeRequest(
            model: .init(token: "gemini-key"),
            messages: [.system("stable instructions"), .user("hello")],
            extraBody: ["cachedContent": .string("cachedContents/caller-cache")]
        ) { _ in
            XCTFail("Must not create a resource when the caller supplied cachedContent")
            throw URLError(.badServerResponse)
        }

        let body = try TestFixtures.requestBody(from: prepared.urlRequest)
        XCTAssertEqual(body["cachedContent"] as? String, "cachedContents/caller-cache")
    }

    func testKnownImplicitOnlyModelsDoNotTriggerCreation() async throws {
        for baseURL in [
            "https://generativelanguage.googleapis.com",
            "https://us-central1-aiplatform.googleapis.com/v1/projects/demo/locations/us-central1/publishers/google/models/gemini-4:generateContent"
        ] {
            let prepared = try await makeRequest(
                model: .init(token: "gemini-key", baseURL: baseURL, modelID: "gemini-4"),
                messages: [.system("stable instructions"), .user("hello")]
            ) { _ in
                XCTFail("Must not create a resource for known implicit-only models")
                throw URLError(.badServerResponse)
            }

            let body = try TestFixtures.requestBody(from: prepared.urlRequest)
            XCTAssertNil(body["cachedContent"])
            XCTAssertNotNil(body["systemInstruction"])
        }
    }

    private func makeRequest(
        model: AIModelInfoValue.GeminiInfo,
        messages: [ChatQuery.ChatCompletionMessageParam],
        extraBody: [String: AnyCodableValue]? = nil,
        stream: Bool = false,
        extraHeaders: [String: String]? = nil,
        cacheTransport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> PreparedGeminiRequest {
        try await makeGeminiURLRequest(
            modelInfo: model,
            messages: messages,
            maxCompletionTokens: 256,
            stop: nil,
            temperature: nil,
            toolChoice: nil,
            tools: nil,
            topP: nil,
            thinkLevel: nil,
            extraBody: extraBody,
            extraHeaders: extraHeaders,
            stream: stream,
            cacheTransport: cacheTransport
        )
    }
}

private actor CacheRequests {
    private(set) var values: [URLRequest] = []

    func append(_ request: URLRequest) {
        values.append(request)
    }
}
