import Foundation

/// 出站消息对图像 / 视频的支持能力
struct MultimediaCapability: Sendable, Equatable {
    var supportsImage: Bool
    var supportsVideo: Bool
    var usesVideoReference = false

    static let none = MultimediaCapability(supportsImage: false, supportsVideo: false)
}

enum MultimediaCapabilityResolver {
    /// 按厂商线路 + 模型匹配解析多模态能力；GPT 与 Codex 登录线路始终放通图像。
    static func resolve(
        family: ProviderFamily,
        wireAPI: AIModelWireAPI,
        model: String
    ) -> MultimediaCapability {
        let id = normalizedModelID(model)

        // MiniMax M2 and older are text-only. M3 supports both Chat and Messages.
        if wireAPI == .completions, (family == .minimax || isMiniMaxModel(id)), !isMiniMaxM3(id) {
            return .none
        }

        var capability = discover(id)

        // TokenDance aliases for retired MiMo 2.5 models redirect to 2.6.
        if family == .tokenDance, ["mimo-v2.5", "mimo-v2.5-pro"].contains(id) {
            capability = MultimediaCapability(supportsImage: true, supportsVideo: true)
        }

        // DeepSeek documents image input on Flash, not on Pro. No video input.
        if family == .deepseek || id.contains("deepseek") {
            capability.supportsImage = isDeepSeekVisionModel(id)
            capability.supportsVideo = false
        }

        // GPT models and every Codex sign-in model (including aliases) pass images
        // through without a local capability allowlist.
        if wireAPI == .codexResponses || wireAPI == .codexCLI || id.hasPrefix("gpt-") || id.hasPrefix("chatgpt-")
            || id == "o1" || id.hasPrefix("o1-") || id == "o3" || id.hasPrefix("o3-") || id.hasPrefix("o4") {
            capability.supportsImage = true
        }

        if family == .openai {
            capability.supportsImage = true
            capability.usesVideoReference = wireAPI == .responses && id == "gpt-6.3-astra"
            capability.supportsVideo = capability.usesVideoReference
        }
        if wireAPI == .codexResponses || wireAPI == .codexCLI {
            capability.supportsVideo = false
        }

        // Anthropic Messages has no standard video block. MiniMax documents
        // a provider extension for its M3 family.
        if wireAPI == .anthropic, !isMiniMaxM3(id) {
            capability.supportsVideo = false
        }

        return capability
    }

    static func normalizedModelID(_ model: String) -> String {
        var id = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slash = id.lastIndex(of: "/") {
            id = String(id[id.index(after: slash)...])
        }
        if let at = id.lastIndex(of: "@") {
            id = String(id[..<at])
        }
        if let colon = id.firstIndex(of: ":") {
            id = String(id[..<colon])
        }
        let bedrockMarkers = [
            "anthropic.", "openai.", "meta.", "amazon.", "google.",
            "mistral.", "xai.", "qwen.", "moonshotai.", "nvidia."
        ]
        for marker in bedrockMarkers {
            if let range = id.range(of: marker, options: .backwards) {
                id = String(id[range.upperBound...])
                break
            }
        }
        return id
    }

    static func isMiniMaxM3(_ model: String) -> Bool {
        let compact = normalizedModelID(model).replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: ".", with: "-")
        return compact == "minimax-m3" || compact.hasPrefix("minimax-m3-")
    }

    private static func isMiniMaxModel(_ id: String) -> Bool {
        let compact = id.replacingOccurrences(of: "_", with: "-")
        return compact.hasPrefix("minimax-m") || compact.hasPrefix("minimax_m")
    }

    private static func isDeepSeekVisionModel(_ id: String) -> Bool {
        let compact = id.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "_", with: "-")
        return ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4-1-flash"].contains {
            compact == $0 || compact.hasPrefix($0 + "-")
        }
    }

    private static func discover(_ id: String) -> MultimediaCapability {
        if id.hasPrefix("gpt-image") || id.hasPrefix("chatgpt-image") {
            return .none
        }
        if id.hasPrefix("veo-") || id.hasPrefix("lyria") || id.hasPrefix("imagen") || id.hasPrefix("seedance") {
            return .none
        }
        if id.contains("codex-spark") {
            return .none
        }

        // 生成/语音/检索类非对话模型（聚合站同 id 走对话时也不吃多模态输入）
        if id.hasPrefix("seedream") || id.hasPrefix("kling") || id.hasPrefix("happyhorse")
            || id.hasPrefix("wan3") || id.hasPrefix("wan-") || id.hasPrefix("minimax-h")
            || id.hasPrefix("sora") || id.hasPrefix("bocha-")
            || id.contains("embedding") || id.contains("rerank")
            || id.contains("-tts") || id.contains("_tts") || id.hasPrefix("tts")
            || id.contains("speech") || id.contains("-asr") || id.contains("_asr")
            || id.contains("-song") || id.contains("web-search") || id.contains("web-reader")
        {
            return .none
        }

        var image = false
        var video = false
        let compact = id.replacingOccurrences(of: ".", with: "-")

        if isMiniMaxM3(id) {
            return MultimediaCapability(supportsImage: true, supportsVideo: true)
        }
        if id.contains("deepseek") {
            return MultimediaCapability(supportsImage: isDeepSeekVisionModel(id), supportsVideo: false)
        }

        // 通用视觉 token
        if id.contains("vision")
            || id.contains("multimodal")
            || id.contains("pixtral")
            || id.contains("llava")
            || id.contains("moondream")
            || id.contains("idefics")
            || id.contains("internvl")
            || id.contains("cogvlm")
            || id.contains("bakllava")
            || id.contains("paligemma")
            || id.contains("minicpm")
            || containsVLToken(id)
        {
            image = true
        }

        // OpenAI
        if id.hasPrefix("gpt-4o")
            || id.hasPrefix("chatgpt-4o")
            || id.hasPrefix("gpt-4.1")
            || id.hasPrefix("gpt-4.5")
            || id.hasPrefix("gpt-5")
            || id.hasPrefix("gpt-4-turbo")
            || id.hasPrefix("gpt-4-vision")
        {
            image = true
        }
        if id == "o1" || id.hasPrefix("o1-") || id == "o3" || id.hasPrefix("o3-") || id.hasPrefix("o4") {
            if !id.hasPrefix("o3-mini") {
                image = true
            }
        }

        // Anthropic Claude（含 fable）
        if id.hasPrefix("claude-3")
            || id.hasPrefix("claude-4")
            || id.hasPrefix("claude-sonnet")
            || id.hasPrefix("claude-opus")
            || id.hasPrefix("claude-haiku")
            || id.hasPrefix("claude-fable")
            || id.hasPrefix("claude-mythos")
        {
            image = true
        }

        // Google Gemini / Gemma
        if id.hasPrefix("gemini"),
           !id.contains("embedding"),
           !id.contains("imagen")
        {
            image = true
            if id.hasPrefix("gemini-1")
                || id.hasPrefix("gemini-2")
                || id.hasPrefix("gemini-3")
                || id.hasPrefix("gemini-flash")
                || id.hasPrefix("gemini-pro")
                || id.contains("omni")
            {
                video = true
            }
        }
        if id.hasPrefix("gemma-3") || id.hasPrefix("gemma-4") || id.hasPrefix("gemma3") || id.hasPrefix("gemma4") {
            image = true
            if id.hasPrefix("gemma-4") || id.hasPrefix("gemma4") {
                video = true
            }
        }

        // xAI Grok 4+（Grok 3 / grok-code 无视觉）
        if id.hasPrefix("grok-4") || id.hasPrefix("grok-imagine") || id.hasPrefix("grok-build") {
            image = true
        }
        if id.contains("grok"), id.contains("vision") || id.contains("image") {
            image = true
        }

        // Meta Llama 4 / Muse Spark
        if id.hasPrefix("llama-4") || id.hasPrefix("llama4") {
            image = true
        }
        if id.hasPrefix("muse-spark") {
            image = true
            video = true
        }

        // Amazon Nova
        if id.hasPrefix("nova-lite") || id.hasPrefix("nova-pro") || id.hasPrefix("nova-2") || id.hasPrefix("nova-micro") {
            image = true
            video = true
        }

        // Mistral 近年视觉（Pixtral 已覆盖；small/medium/large 2025+）
        if id.hasPrefix("mistral-small-")
            || id.hasPrefix("mistral-medium-")
            || id.hasPrefix("mistral-large-")
            || id.hasPrefix("ministral-3")
        {
            image = true
        }

        // Cohere / Perplexity / Vercel v0
        if id.hasPrefix("command-a-plus") || id.contains("aya-vision") {
            image = true
        }
        if id.hasPrefix("sonar") {
            image = true
        }
        if id.hasPrefix("v0-") {
            image = true
        }

        // Qwen：VL/Omni/QVQ + 3.5/3.6/3.8/4 原生多模态；3.6-max、3.7-max 为纯文本
        if id.contains("qwen") && (containsVLToken(id) || id.contains("vl")) {
            image = true
            video = true
        }
        // 3.6-max 与 3.7-max 同为面向 Agent 负载的纯文本旗舰；ocr 变体仅支持图像；
        // 4 代全系放通（含 qwen4-max-preview，官方视觉理解矩阵已列入图像+视频）。
        if hasQwenGeneration(compact, "3-5")
            || hasQwenGeneration(compact, "3-6") && !compact.contains("max")
            || hasQwenGeneration(compact, "3-8")
            || hasQwenGeneration(compact, "4")
        {
            image = true
            video = !compact.contains("ocr")
        }
        if hasQwenGeneration(compact, "3-7"), !compact.contains("max") {
            image = true
            video = true
        }
        if id.hasPrefix("qvq") || id.contains("qvq") {
            image = true
            video = true
        }

        // GLM-4V / 5V / 5.3-flash（glm-5 / 5.1 / 5.2 / 5.3 正文模型为文本）
        if id.contains("glm-4v")
            || id.contains("glm4v")
            || id.contains("glm4.5v")
            || id.contains("glm-4.5v")
            || id.contains("glm-4.6v")
            || id.contains("glm4.6v")
            || id.contains("glm-4.1v")
            || id.contains("glm-5v")
            || compact.contains("glm-5-3-flash")
            || compact.contains("glm-53-flash")
        {
            image = true
            video = true
        }

        if compact == "glm-5-4" || compact.hasPrefix("glm-5-4-") {
            image = true
            video = true
        }
        if id == "hy4" || id.hasPrefix("hy4-flash") {
            image = true
        }

        // Moonshot Kimi 视觉代（含 k2-6 横杠别名）
        if id.contains("moonshot"), id.contains("vision") {
            image = true
        }
        if compact.hasPrefix("kimi-k2-5")
            || compact.hasPrefix("kimi-k2-6")
            || compact.hasPrefix("kimi-k2-7")
            || compact.hasPrefix("kimi-k3")
            || compact.hasPrefix("kimi-for-coding")
        {
            image = true
            video = true
        }

        // Xiaomi MiMo（v2.5 非 Pro 与 v2.6 全系全模态；TTS 已被上方统一拦截；omni 另含图）
        if (compact.contains("mimo-v2-5") || compact.contains("mimo-v25")),
           !compact.contains("pro")
        {
            image = true
            video = true
        }
        if compact.contains("mimo-v2-6") || compact.contains("mimo-v26") {
            image = true
            video = true
        }
        if id.contains("mimo"), id.contains("omni") {
            image = true
        }

        // ByteDance Seed / Doubao（seed-evolving 当前等价 Seed-2.1-Pro）
        if id.hasPrefix("doubao-seed") || id.contains("doubao-1.5-vision") {
            image = true
            video = true
        }
        if compact.hasPrefix("seed-1-") || compact.hasPrefix("seed-2-")
            || compact == "seed-1" || compact == "seed-2"
            || compact.hasPrefix("seed-evolving")
        {
            image = true
            video = true
        }

        // StepFun（step-3.x 除 3.5 推理版外、step-5 原生支持图像与视频输入）/ Baidu ERNIE / NVIDIA Nemotron VL / OpenCode ox-alpha
        if compact.hasPrefix("step-5")
            || compact.hasPrefix("step-3") && !compact.hasPrefix("step-3-5")
        {
            image = true
            video = true
        }
        if id.contains("ernie"), id.contains("vl") || id.contains("vision") {
            image = true
            video = true
        }
        if id.contains("nemotron"), id.contains("vl") || id.contains("omni") || id.contains("vision") {
            image = true
        }
        if compact.hasPrefix("ox-alpha") {
            image = true
            video = true
        }

        // Dots Studio（多模态理解，确认图像输入）
        if compact.hasPrefix("dots-") {
            image = true
        }

        // Video 通用
        if id.contains("video") || id.contains("omni") {
            video = true
            image = true
        }

        return MultimediaCapability(supportsImage: image, supportsVideo: video)
    }

    /// `qwen3.5` / `qwen3-5` / `qwen-3-5`
    private static func hasQwenGeneration(_ compact: String, _ generation: String) -> Bool {
        compact.hasPrefix("qwen\(generation)") || compact.hasPrefix("qwen-\(generation)")
    }

    /// `vl` 作为片段：-vl- / vlplus / -vl / _vl_，避免单独字母误伤。
    private static func containsVLToken(_ id: String) -> Bool {
        if id.contains("-vl-") || id.contains("_vl_") || id.contains(".vl.") {
            return true
        }
        if id.contains("vlplus") || id.contains("vl-plus") || id.contains("vl_plus") {
            return true
        }
        if id.hasSuffix("-vl") || id.hasSuffix("_vl") || id.hasSuffix(".vl") {
            return true
        }
        if id.hasPrefix("vl-") || id.hasPrefix("vl_") {
            return true
        }
        // qwen3-vl / qwen-vl
        if id.contains("qwen") && id.contains("vl") {
            return true
        }
        return false
    }
}

/// 不支持多媒体时：保留文本并追加提示，避免整条删除导致 tool_call 不配对
nonisolated func plaintextReplacingUnsupportedMultimedia(
    texts: [String],
    hasImage: Bool,
    hasVideo: Bool
) -> String {
    var segments = texts.filter { !$0.isEmpty }
    if hasImage {
        segments.append("image 不支持")
    }
    if hasVideo {
        segments.append("video 不支持")
    }
    return segments.joined(separator: "\n")
}

/// 按能力过滤图/视频：全不支持则降为纯文本；部分支持则保留可用 parts 并追加提示
nonisolated func finalizeMultimediaContentParts(
    encodedParts: [[String: Any]],
    texts: [String],
    hasUnsupportedImage: Bool,
    hasUnsupportedVideo: Bool,
    keptSupportedMedia: Bool,
    forceArray: Bool = false
) -> Any {
    let hasUnsupported = hasUnsupportedImage || hasUnsupportedVideo
    if !hasUnsupported {
        return encodedParts
    }
    if !keptSupportedMedia {
        let plain = plaintextReplacingUnsupportedMultimedia(
            texts: texts,
            hasImage: hasUnsupportedImage,
            hasVideo: hasUnsupportedVideo
        )
        if forceArray {
            return [["type": "text", "text": plain] as [String: Any]]
        }
        return plain
    }
    var parts = encodedParts
    if hasUnsupportedImage {
        parts.append(["type": "text", "text": "image 不支持"])
    }
    if hasUnsupportedVideo {
        parts.append(["type": "text", "text": "video 不支持"])
    }
    return parts
}
