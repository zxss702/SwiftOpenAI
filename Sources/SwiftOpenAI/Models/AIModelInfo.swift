import Foundation

// MARK: - AI Model Info

public enum AIModelWireAPI: String, Codable, Sendable, Hashable {
    case completions
    case responses
    case codexResponses
    case codexCLI
    case anthropic
    case gemini
}

/// AI 模型配置信息
///
/// 对外统一暴露为一个值类型，内部区分多条传输线路：
/// - `chat/completions`
/// - 通用 `/responses`
/// - Codex SIWC（`https://api.openai.com/v1`，复用 Responses 协议）
/// - Codex CLI（ChatGPT backend，模拟 `codex-rs` 登录）
/// - Anthropic Messages API（`/v1/messages`）
/// - Gemini API（`/v1beta/models/{model}:generateContent`）
///
/// 端点统一用完整 `baseURL` 配置（如 `https://api.deepseek.com`、`http://localhost:8080`），
/// 库再按线路追加资源路径。
public enum AIModelInfoValue: Sendable, Codable, Hashable {
    case completions(CompletionsInfo)
    case responses(ResponsesInfo)
    case codex(CodexInfo)
    case codexCLI(CodexCLIInfo)
    case anthropic(AnthropicInfo)
    case gemini(GeminiInfo)

    /// Completions 便捷初始化。
    public init(
        token: String,
        baseURL: String = "https://api.openai.com/v1",
        modelID: String = "gpt-4"
    ) {
        self = .completions(
            CompletionsInfo(
                token: token,
                baseURL: baseURL,
                modelID: modelID
            )
        )
    }

    public var wireAPI: AIModelWireAPI {
        switch self {
        case .completions:
            return .completions
        case .responses:
            return .responses
        case .codex:
            return .codexResponses
        case .codexCLI:
            return .codexCLI
        case .anthropic:
            return .anthropic
        case .gemini:
            return .gemini
        }
    }

    public var modelID: String {
        switch self {
        case .completions(let info):
            return info.modelID
        case .responses(let info):
            return info.modelID
        case .codex(let info):
            return info.modelID
        case .codexCLI(let info):
            return info.modelID
        case .anthropic(let info):
            return info.modelID
        case .gemini(let info):
            return info.modelID
        }
    }

    /// completions / responses / anthropic / gemini 返回 API key，codex 返回 access token。
    public var token: String {
        switch self {
        case .completions(let info):
            return info.token
        case .responses(let info):
            return info.token
        case .codex(let info):
            return info.accessToken
        case .codexCLI(let info):
            return info.accessToken
        case .anthropic(let info):
            return info.token
        case .gemini(let info):
            return info.token
        }
    }

    /// 配置的 API 根 URL 字符串。
    public var baseURL: String {
        switch self {
        case .completions(let info):
            return info.baseURL
        case .responses(let info):
            return info.baseURL
        case .codex(let info):
            return info.baseURL
        case .codexCLI(let info):
            return info.baseURL
        case .anthropic(let info):
            return info.baseURL
        case .gemini(let info):
            return info.baseURL
        }
    }

    /// 解析后的配置根 URL；无效时为 `nil`。
    public var resolvedURL: URL? {
        try? APIBaseURL.parse(baseURL)
    }

    /// 配置 URL 的 path（无 path 时为空字符串）。
    public var configuredPath: String {
        APIBaseURL.configuredPath(of: baseURL)
    }

    public var completionsInfo: CompletionsInfo? {
        guard case .completions(let info) = self else { return nil }
        return info
    }

    public var responsesInfo: ResponsesInfo? {
        guard case .responses(let info) = self else { return nil }
        return info
    }

    public var codexInfo: CodexInfo? {
        guard case .codex(let info) = self else { return nil }
        return info
    }

    public var codexCLIInfo: CodexCLIInfo? {
        guard case .codexCLI(let info) = self else { return nil }
        return info
    }

    public var anthropicInfo: AnthropicInfo? {
        guard case .anthropic(let info) = self else { return nil }
        return info
    }

    public var geminiInfo: GeminiInfo? {
        guard case .gemini(let info) = self else { return nil }
        return info
    }

    public var isResponses: Bool {
        if case .responses = self {
            return true
        }
        return false
    }

    public var isCodex: Bool {
        if case .codex = self {
            return true
        }
        return false
    }

    public var isCodexCLI: Bool {
        if case .codexCLI = self {
            return true
        }
        return false
    }

    public var isAnthropic: Bool {
        if case .anthropic = self {
            return true
        }
        return false
    }

    public var isGemini: Bool {
        if case .gemini = self {
            return true
        }
        return false
    }

    public struct CompletionsInfo: Sendable, Codable, Hashable {
        /// API 访问令牌
        public let token: String

        /// API 根 URL（默认 `https://api.openai.com/v1`，请求时追加 `/chat/completions`）
        public let baseURL: String

        /// 模型标识符
        public let modelID: String

        public init(
            token: String,
            baseURL: String = "https://api.openai.com/v1",
            modelID: String = "gpt-4"
        ) {
            self.token = token
            self.baseURL = APIBaseURL.normalize(baseURL)
            self.modelID = modelID
        }

        public var resolvedURL: URL? {
            try? APIBaseURL.parse(baseURL)
        }
    }

    /// 通用 OpenAI Responses API（`/responses`）配置
    public struct ResponsesInfo: Sendable, Codable, Hashable {
        /// API 访问令牌
        public let token: String

        /// API 根 URL（默认 `https://api.openai.com/v1`，请求时追加 `/responses`）
        public let baseURL: String

        /// 模型标识符
        public let modelID: String

        public init(
            token: String,
            baseURL: String = "https://api.openai.com/v1",
            modelID: String = "gpt-4"
        ) {
            self.token = token
            self.baseURL = APIBaseURL.normalize(baseURL)
            self.modelID = modelID
        }

        public var resolvedURL: URL? {
            try? APIBaseURL.parse(baseURL)
        }

        public var defaultHeaders: [String: String] {
            [
                "Authorization": "Bearer \(token)"
            ]
        }
    }

    /// Sign in with ChatGPT 套餐授权；保留 Codex 命名，与 API key Responses 配置分离。
    public struct CodexInfo: Sendable, Codable, Hashable {
        public let accessToken: String
        public let modelID: String
        public var baseURL: String { "https://api.openai.com/v1" }

        public init(accessToken: String, modelID: String = "gpt-5.6-luna") {
            self.accessToken = accessToken
            self.modelID = modelID
        }

        public var resolvedURL: URL? { URL(string: baseURL) }

        public var defaultHeaders: [String: String] {
            ["Authorization": "Bearer \(accessToken)"]
        }
    }

    /// 模拟 `codex-rs` CLI 登录的 ChatGPT 后端配置（`https://chatgpt.com/backend-api/codex`）。
    public struct CodexCLIInfo: Sendable, Codable, Hashable {
        public static let defaultBaseURL = "https://chatgpt.com/backend-api/codex"
        public static let defaultOriginator = "codex_cli_rs"
        public static let defaultUserAgent = "codex_cli_rs/0.180.0 (macOS)"

        public let accessToken: String
        public let accountID: String
        public let modelID: String
        /// API 根 URL（默认 `https://chatgpt.com/backend-api/codex`，请求时追加 `/responses`）
        public let baseURL: String
        public let isFedRAMPAccount: Bool

        public init(
            accessToken: String,
            accountID: String,
            modelID: String = "gpt-5.6-luna",
            baseURL: String = Self.defaultBaseURL,
            isFedRAMPAccount: Bool = false
        ) {
            self.accessToken = accessToken
            self.accountID = accountID
            self.modelID = modelID
            self.baseURL = APIBaseURL.normalize(baseURL)
            self.isFedRAMPAccount = isFedRAMPAccount
        }

        public var resolvedURL: URL? {
            try? APIBaseURL.parse(baseURL)
        }

        public var defaultHeaders: [String: String] {
            var headers: [String: String] = [
                "Authorization": "Bearer \(accessToken)",
                "ChatGPT-Account-ID": accountID,
                "originator": Self.defaultOriginator,
                "User-Agent": Self.defaultUserAgent
            ]
            if isFedRAMPAccount {
                headers["X-OpenAI-Fedramp"] = "true"
            }
            return headers
        }
    }

    /// Anthropic Messages API（`/messages`）配置
    public struct AnthropicInfo: Sendable, Codable, Hashable {
        /// API 访问令牌（`x-api-key`）
        public let token: String

        /// API 根 URL（默认 `https://api.anthropic.com`，请求时追加 `/v1/messages`）
        public let baseURL: String

        /// 模型标识符
        public let modelID: String

        /// Anthropic API 版本头
        public let apiVersion: String

        public init(
            token: String,
            baseURL: String = "https://api.anthropic.com",
            modelID: String = "claude-sonnet-4-5",
            apiVersion: String = "2023-06-01"
        ) {
            self.token = token
            self.baseURL = APIBaseURL.normalize(baseURL)
            self.modelID = modelID
            self.apiVersion = apiVersion
        }

        public var resolvedURL: URL? {
            try? APIBaseURL.parse(baseURL)
        }

        public var defaultHeaders: [String: String] {
            [
                "x-api-key": token,
                "anthropic-version": apiVersion
            ]
        }
    }

    /// Gemini API（`/v1beta/models/{model}:generateContent`）配置
    public struct GeminiInfo: Sendable, Codable, Hashable {
        /// API 访问令牌（`x-goog-api-key`）
        public let token: String

        /// API 根 URL（默认 `https://generativelanguage.googleapis.com`，请求时追加 `/v1beta/models/{model}:generateContent`）
        public let baseURL: String

        /// 模型标识符
        public let modelID: String

        public init(
            token: String,
            baseURL: String = "https://generativelanguage.googleapis.com",
            modelID: String = "gemini-2.5-flash"
        ) {
            self.token = token
            self.baseURL = APIBaseURL.normalize(baseURL)
            self.modelID = modelID
        }

        public var resolvedURL: URL? {
            try? APIBaseURL.parse(baseURL)
        }

        public var defaultHeaders: [String: String] {
            [
                "x-goog-api-key": token
            ]
        }
    }
}

// MARK: - Errors

/// OpenAI 错误类型
///
/// 定义 OpenAI API 操作中可能发生的各种错误。
public nonisolated enum OpenAIError: Error, LocalizedError {
    /// 缺少模型 ID
    case missingModelID

    /// 无效的 URL
    case invalidURL

    /// 缺少 API 令牌
    case missingToken

    /// 网络错误
    case networkError(Error)

    /// 解码错误
    case decodingError(Error)

    /// 流式传输错误
    case streamingError(String)

    /// 无效的响应
    case invalidResponse(String, code: Int)

    /// 当前厂商不支持此能力
    case providerUnsupported(String)

    /// 参数组合不受支持
    case unsupportedParameterCombination(String)

    /// 请求体超过厂商字节上限（如 DeepSeek 48 MiB）
    case requestBodyTooLarge(String)

    /// 连接空闲超时：超过设定时长没有任何字节往来（见 ``openAINetworkIdleTimeout``）
    case connectionIdleTimeout

    /// 网络连接丢失：发起前或进行中检测到网络路径失效（如 Wi-Fi 断开）
    case networkConnectionLost

    /// 错误的本地化描述
    public var errorDescription: String? {
        switch self {
        case .missingModelID:
            return "缺少模型ID"
        case .invalidURL:
            return "无效的URL"
        case .missingToken:
            return "缺少API密钥"
        case .networkError(let error):
            return "网络错误: \(error.localizedDescription)"
        case .decodingError(let error):
            return "解码错误: \(error.localizedDescription)"
        case .streamingError(let message):
            return "流式传输错误: \(message)"
        case .invalidResponse(let message, _):
            return "无效的响应: \(message)"
        case .providerUnsupported(let message):
            return "厂商能力不支持: \(message)"
        case .unsupportedParameterCombination(let message):
            return "参数组合不支持: \(message)"
        case .requestBodyTooLarge(let message):
            return "请求体过大: \(message)"
        case .connectionIdleTimeout:
            return "连接空闲超时: 长时间没有数据传输"
        case .networkConnectionLost:
            return "网络连接已断开"
        }
    }
}
