import Foundation
import XueCore

/// One built-in provider preset (the dsh/Magpie pattern): the company card
/// decides protocol, endpoint, and a small curated model list, so the only
/// required user input is the API key. Model lists are refreshed online by
/// the probe; the curated ids are the offline fallback, never a secret.
struct ModelServicePreset: Identifiable, Equatable {
    let id: String
    let name: String
    let serviceProtocol: ModelServiceProtocol
    /// Full endpoint saved into settings (base + protocol route).
    let endpoint: String
    let defaultModelID: String
    let knownModelIDs: [String]
}

enum ModelServicePresets {
    static let all: [ModelServicePreset] = [
        ModelServicePreset(
            id: "deepseek", name: "DeepSeek",
            serviceProtocol: .openAICompletions,
            endpoint: "https://api.deepseek.com/v1/chat/completions",
            defaultModelID: "deepseek-chat",
            knownModelIDs: ["deepseek-chat", "deepseek-reasoner"]
        ),
        ModelServicePreset(
            id: "zhipu", name: "智谱 GLM",
            serviceProtocol: .openAICompletions,
            endpoint: "https://open.bigmodel.cn/api/paas/v4/chat/completions",
            defaultModelID: "glm-4.6",
            knownModelIDs: ["glm-4.6", "glm-4.5"]
        ),
        ModelServicePreset(
            id: "moonshot", name: "Kimi",
            serviceProtocol: .openAICompletions,
            endpoint: "https://api.moonshot.cn/v1/chat/completions",
            defaultModelID: "kimi-k2-turbo-preview",
            knownModelIDs: ["kimi-k2-turbo-preview", "kimi-k2-instruct"]
        ),
        ModelServicePreset(
            id: "qwen", name: "通义 Qwen",
            serviceProtocol: .openAICompletions,
            endpoint: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
            defaultModelID: "qwen-plus",
            knownModelIDs: ["qwen-plus", "qwen-max"]
        ),
        ModelServicePreset(
            id: "openai", name: "OpenAI",
            serviceProtocol: .openAICompletions,
            endpoint: "https://api.openai.com/v1/chat/completions",
            defaultModelID: "gpt-4o-mini",
            knownModelIDs: ["gpt-4o-mini", "gpt-4o"]
        ),
        ModelServicePreset(
            id: "openrouter", name: "OpenRouter",
            serviceProtocol: .openAICompletions,
            endpoint: "https://openrouter.ai/api/v1/chat/completions",
            defaultModelID: "openrouter/auto",
            knownModelIDs: ["openrouter/auto"]
        ),
        ModelServicePreset(
            id: "anthropic", name: "Anthropic",
            serviceProtocol: .anthropicMessages,
            endpoint: "https://api.anthropic.com/v1/messages",
            defaultModelID: "claude-sonnet-4-5",
            knownModelIDs: ["claude-sonnet-4-5", "claude-haiku-4-5"]
        )
    ]
}
