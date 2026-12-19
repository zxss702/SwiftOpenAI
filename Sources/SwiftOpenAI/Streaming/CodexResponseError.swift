import Foundation

public struct CodexResponseError: Error, LocalizedError, Sendable {
    public let statusCode: Int
    public let code: String?
    public let param: String?
    public let message: String
    public let requestID: String?

    public var errorDescription: String? {
        switch code {
        case "subscription_sharing_usage_limit_exceeded":
            return "您已达到 chatGPT 限额，请稍后再试!"
        case "subscription_sharing_user_not_eligible":
            return "当前账户不支持在神衍中使用 chatGPT 模型。"
        case "subscription_sharing_usage_unavailable":
            return "暂时无法查询 ChatGPT 用量，请稍后再试。"
        case "subscription_sharing_user_unavailable":
            return "暂时无法获取 ChatGPT 账户信息，请稍后再试。"
        case "subscription_sharing_unsupported_capability":
            return "ChatGPT 不支持本次请求中的功能或设置，请调整后重试。"
        case "subscription_sharing_route_not_supported":
            return "此操作不支持通过 ChatGPT 登录方式执行。"
        case "subscription_sharing_invalid_user":
            return "暂时无法验证您的 ChatGPT 账户，请检查登录状态。"
        case "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
            return "当前 ChatGPT 授权不允许执行此操作。"
        default:
            switch statusCode {
            case 401: return "无法验证 ChatGPT 登录状态，请检查账户和授权。"
            case 403: return "由于权限或服务限制，ChatGPT 无法处理本次请求。"
            case 429: return "ChatGPT 请求过于频繁，请稍后再试。"
            case 500...599: return "ChatGPT 服务暂时不可用，请稍后再试。"
            default: return "ChatGPT 请求失败，请稍后再试。"
            }
        }
    }
}

nonisolated func codexResponseError(_ object: [String: Any], body: String, status: Int, requestID: String?) -> CodexResponseError {
    let response = object["response"] as? [String: Any]
    let error = response?["error"] as? [String: Any] ?? object["error"] as? [String: Any] ?? object
    return CodexResponseError(statusCode: status, code: error["code"] as? String,
        param: error["param"] as? String,
        message: error["message"] as? String ?? object["detail"] as? String ?? body, requestID: requestID)
}

nonisolated func codexHTTPError(body: String, status: Int, requestID: String?) -> CodexResponseError {
    let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
    return codexResponseError(object ?? [:], body: body, status: status, requestID: requestID)
}
