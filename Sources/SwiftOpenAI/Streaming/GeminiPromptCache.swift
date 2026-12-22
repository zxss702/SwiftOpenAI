import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

typealias GeminiCacheTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// Cache names are scoped to the resource endpoint, effective headers and exact cached payload.
private actor GeminiPromptCache {
    static let shared = GeminiPromptCache()

    struct Resource: Sendable {
        let name: String
        let expiresAt: Date?
    }

    private var resources: [String: Resource] = [:]

    func resource(for request: URLRequest, transport: @escaping GeminiCacheTransport) async throws -> Resource? {
        let headers = (request.allHTTPHeaderFields ?? [:]).map { "\($0.key.lowercased()):\($0.value)" }.sorted()
        guard let url = request.url else { throw OpenAIError.invalidURL }
        let scope = try JSONSerialization.data(withJSONObject: [url.absoluteString, headers] as [Any])
        let key = ContentBlocksCrypto.sha256Hex(of: scope) + ContentBlocksCrypto.sha256Hex(of: request.httpBody ?? Data())
        let cutoff = Date().addingTimeInterval(5)
        if let resource = resources[key], let expiry = resource.expiresAt, expiry > cutoff {
            return resource
        }
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse else {
            throw OpenAIError.invalidResponse("Gemini 缓存响应无效", code: 0)
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if !(200...299).contains(response.statusCode) {
            let message = (json?["error"] as? [String: Any])?["message"] as? String
                ?? String(decoding: data, as: UTF8.self)
            let detail = message.lowercased()
            // Cache permissions, quotas and minimum context length can differ from generation.
            if [401, 403, 404, 405, 413, 429, 501].contains(response.statusCode)
                || ([400, 422].contains(response.statusCode)
                    && (detail.contains("cache") || detail.contains("token") || detail.contains("not supported"))) {
                return nil
            }
            throw mapModelHTTPError(message: message, code: response.statusCode, requestID: nil)
        }
        guard let name = json?["name"] as? String, !name.isEmpty else { return nil }
        let expiry = (json?["expireTime"] ?? json?["expire_time"]) as? String
        let date = expiry.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
        let resource = Resource(name: name, expiresAt: date)
        resources = resources.filter { ($0.value.expiresAt ?? .distantPast) > cutoff }
        resources[key] = resource
        return resource
    }
}

nonisolated func applyGeminiPromptCache(
    to body: inout [String: Any],
    request: URLRequest,
    transport: @escaping GeminiCacheTransport
) async throws {
    guard body["cachedContent"] == nil, body["cached_content"] == nil,
          let url = request.url,
          var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let contents = body["contents"] as? [[String: Any]], !contents.isEmpty else { return }
    let path = components.path
    let host = components.host?.lowercased() ?? ""
    let vertex = host == "aiplatform.googleapis.com" || host.hasSuffix("-aiplatform.googleapis.com")
    let developer = ProviderFamilyResolver.resolve(host: host) == .gemini
    guard let models = path.range(of: "/models/", options: .backwards),
          let method = path.range(of: ":", options: .backwards), models.upperBound < method.lowerBound else { return }
    let modelID = String(path[models.upperBound..<method.lowerBound])
    let normalizedModel = modelID.lowercased()
    // Gemini 4 only supports implicit caching on the official Google endpoints.
    if (developer || vertex) && normalizedModel.hasPrefix("gemini-4") {
        return
    }

    var cacheBody: [String: Any] = ["model": "models/\(modelID)", "ttl": "300s"]
    if vertex {
        guard let projects = path.range(of: "/projects/"),
              let publisher = path.range(of: "/publishers/"), projects.lowerBound < publisher.lowerBound else { return }
        cacheBody["model"] = "projects/\(path[projects.upperBound..<method.lowerBound])"
        components.path = String(path[..<publisher.lowerBound]) + "/cachedContents"
    } else {
        components.path = String(path[..<models.lowerBound]) + "/cachedContents"
    }
    components.queryItems = components.queryItems?.filter { $0.name != "alt" }
    if components.queryItems?.isEmpty == true { components.queryItems = nil }
    guard let cacheURL = components.url else { return }

    var cachedKeys: [String] = []
    for key in ["systemInstruction", "system_instruction", "tools", "toolConfig", "tool_config"] {
        if let value = body[key] {
            cacheBody[key] = value
            cachedKeys.append(key)
        }
    }
    // Keep the live turn intact. Without an explicit stable instruction, only a complete
    // first user/model exchange is reusable; never cut through a function call/result pair.
    var prefixCount = 0
    if cacheBody["systemInstruction"] == nil, cacheBody["system_instruction"] == nil,
       contents.count >= 3, contents[0]["role"] as? String == "user", contents[1]["role"] as? String == "model",
       contents[2]["role"] as? String == "user",
       (contents[1]["parts"] as? [[String: Any]])?.allSatisfy({ $0["functionCall"] == nil }) == true,
       (contents[2]["parts"] as? [[String: Any]])?.allSatisfy({ $0["functionResponse"] == nil }) == true {
        prefixCount = 2
        cacheBody["contents"] = Array(contents.prefix(prefixCount))
    }
    guard !cachedKeys.isEmpty || prefixCount > 0 else { return }
    var cacheRequest = request
    cacheRequest.url = cacheURL
    cacheRequest.setValue("application/json", forHTTPHeaderField: "Accept")
    cacheRequest.httpBody = try JSONSerialization.data(withJSONObject: cacheBody, options: [.sortedKeys])

    try Task.checkCancellation()
    let resource = try await GeminiPromptCache.shared.resource(for: cacheRequest, transport: transport)
    try Task.checkCancellation()
    guard let resource else { return }
    for key in cachedKeys { body.removeValue(forKey: key) }
    if prefixCount > 0 { body["contents"] = Array(contents.dropFirst(prefixCount)) }
    body["cachedContent"] = resource.name
}
