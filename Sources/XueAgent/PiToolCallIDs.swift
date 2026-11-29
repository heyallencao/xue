import CryptoKit
import Foundation
import PiSwiftAI

/// Request-only compatibility for PiSwift f8696524. Pi normalizes cross-model
/// IDs at serialization, after the coding converter. Reserve and compare the
/// final wire IDs, including normalization/truncation collisions, before choosing
/// aliases. Native valid IDs survive unchanged. The tree and pair structure are
/// never modified; all allocation state belongs to this single request.
package enum PiToolCallIDs {
    package static func normalized(_ messages: [Message], model: Model) -> [Message] {
        var ignored = 0
        return normalized(messages, model: model, suffixCandidateCount: &ignored)
    }

    /// Counts suffix candidates rather than wall time so checks can pin the
    /// allocator's linear behavior for thousands of repeated IDs.
    package static func normalized(
        _ messages: [Message], model: Model, suffixCandidateCount: inout Int
    ) -> [Message] {
        suffixCandidateCount = 0
        var reserved = Set<String>()
        for message in messages {
            switch message {
            case .assistant(let assistant):
                for block in assistant.content {
                    guard case .toolCall(let call) = block else { continue }
                    reserved.formUnion(keys(call.id, source: assistant, model: model))
                }
            case .toolResult(let result): reserved.insert(result.toolCallId)
            default: break
            }
        }
        var used = Set<String>()
        var nextSuffix: [String: Int] = [:]
        var batch: [String: String] = [:]
        return messages.map { message in
            switch message {
            case .assistant(var assistant):
                batch = [:]
                let source = assistant
                assistant.content = assistant.content.map { block in
                    guard case .toolCall(var call) = block else { return block }
                    let original = call.id
                    if let mapped = batch[original] {
                        call.id = mapped // Same-batch ambiguity is not pair repair.
                    } else {
                        let base = projected(original, source: source, model: model)
                        // Use the final ID when it is stable under Pi's next
                        // normalization pass. Foreign Responses item hashes
                        // need their preimage instead (Pi hashes them again).
                        var candidate = projected(base, source: source, model: model) == base ? base : original
                        var candidateKeys = keys(candidate, source: source, model: model)
                        if candidateKeys.contains(where: used.contains) {
                            var attempt = nextSuffix[base] ?? 1
                            repeat {
                                suffixCandidateCount += 1
                                let suffix = "_xue\(attempt)"
                                let limit = model.api == .openAICompletions ? 40 : 64
                                candidate = parts(base).map {
                                    String($0.prefix(max(0, limit - suffix.count))) + suffix
                                }.joined(separator: "|")
                                candidateKeys = keys(candidate, source: source, model: model)
                                attempt += 1
                            } while candidateKeys.contains(where: used.contains) ||
                                candidateKeys.contains(where: reserved.contains)
                            nextSuffix[base] = attempt
                        }
                        call.id = candidate
                        used.formUnion(candidateKeys)
                        batch[original] = candidate
                    }
                    return .toolCall(call)
                }
                return .assistant(assistant)
            case .toolResult(var result):
                result.toolCallId = batch[result.toolCallId] ?? result.toolCallId
                return .toolResult(result)
            default: return message
            }
        }
    }

    private static func parts(_ id: String) -> [String] {
        id.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    }

    /// Raw aliases must also be unique: Pi's later transform keeps a request-wide
    /// raw-ID map for results. Responses additionally splits call_id and item id,
    /// and drops item id when replaying another model on the same provider/API.
    private static func keys(_ id: String, source: AssistantMessage, model: Model) -> [String] {
        let projected = projected(id, source: source, model: model)
        switch model.api {
        case .openAIResponses:
            let values = parts(projected)
            var keys = [id, projected, values[0]]
            let differentModel = source.model != model.id && source.provider == model.provider && source.api == model.api
            if values.count > 1, !differentModel, values[1].hasPrefix("fc_"), values[1].count <= 64 {
                keys.append(values[1])
            }
            return keys
        default: return [id, projected]
        }
    }

    /// Only the pinned providers' ID rules are mirrored here; Pi still owns the
    /// encoder, filtering, content conversion and result synthesis. Keep source
    /// metadata intact so Pi applies its usual thinking/signature rules. Project
    /// candidates again when checking them because foreign Responses item hashes
    /// are deliberately not idempotent.
    private static func projected(_ id: String, source: AssistantMessage, model: Model) -> String {
        let sameModel = source.provider == model.provider && source.api == model.api && source.model == model.id
        guard !sameModel else { return id }
        switch model.api {
        case .openAIResponses:
            let allowed = ["openai", "openai-codex", "opencode"].contains(model.provider)
            guard allowed, id.contains("|") else { return responsePart(id) }
            let values = parts(id)
            let foreign = source.provider != model.provider || source.api != model.api
            var item = foreign ? "fc_\(responsesHash(values[1]))" : responsePart(values[1])
            if !item.hasPrefix("fc_") { item = responsePart("fc_\(item)") }
            return "\(responsePart(values[0]))|\(item)"
        case .openAICompletions:
            if id.contains("|") {
                let values = parts(id).map { String($0.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }) }
                let combined = values[0] + (values[1].isEmpty ? "" : "_" + values[1])
                if combined.count <= 40 { return combined }
                let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8)
                return "\(values[0].prefix(31))_\(hash)"
            }
            if model.provider == "openai" { return String(id.prefix(40)) }
            if model.provider == "github-copilot", model.id.lowercased().contains("claude") {
                return String(id.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }.prefix(64))
            }
            return id
        case .anthropicMessages:
            return String(sanitized(id).prefix(64))
        default: return id
        }
    }

    private static func sanitized(_ value: String) -> String {
        value.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
    }

    private static func responsePart(_ value: String) -> String {
        String(sanitized(value).prefix(64)).replacingOccurrences(of: "_+$", with: "", options: .regularExpression)
    }

    private static func responsesHash(_ value: String) -> String {
        var h1: UInt32 = 0xdeadbeef
        var h2: UInt32 = 0x41c6ce57
        for unit in value.utf16 {
            h1 = (h1 ^ UInt32(unit)) &* 2_654_435_761
            h2 = (h2 ^ UInt32(unit)) &* 1_597_334_677
        }
        h1 = ((h1 ^ (h1 >> 16)) &* 2_246_822_507) ^ ((h2 ^ (h2 >> 13)) &* 3_266_489_909)
        h2 = ((h2 ^ (h2 >> 16)) &* 2_246_822_507) ^ ((h1 ^ (h1 >> 13)) &* 3_266_489_909)
        return String(h2, radix: 36) + String(h1, radix: 36)
    }
}
