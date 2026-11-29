import Foundation
import PiSwiftAI
import PiSwiftAgent

/// Request-only hygiene. The session owns history, protocol recovery and compaction.
public enum ConversationRequestContext {
    public static func prepare(_ messages: [AgentMessage]) -> [AgentMessage] {
        expiringOldDeviceResults(ConversationPartialReply.standardized(messages))
    }

    private static func expiringOldDeviceResults(_ messages: [AgentMessage]) -> [AgentMessage] {
        let deviceIndices = messages.indices.filter { index in
            if case .toolResult(let result) = messages[index] { return result.toolName.hasPrefix("device_") }
            return false
        }
        let latestObservation = deviceIndices.last { index in
            guard case .toolResult(let result) = messages[index] else { return false }
            // Actions and verification can also return a fresh observation.
            return result.toolName == "device_observe" || result.content.contains { block in
                switch block {
                case .image: return true
                case .text(let text):
                    let body = (try? JSONSerialization.jsonObject(with: Data(text.text.utf8))) as? [String: Any]
                    return body?["observation"] is [String: Any]
                default: return false
                }
            }
        }
        let kept = Set([latestObservation, deviceIndices.last].compactMap { $0 })
        return messages.enumerated().map { index, message in
            switch message {
            case .toolResult(var result) where result.toolName.hasPrefix("device_") && !kept.contains(index):
                result.content = [.text(TextContent(text: ConversationMessageSafety.expiredObservation))]
                result.details = nil
                result.nestedCalls = nil
                return .toolResult(result)
            case .assistant(let assistant) where assistant.stopReason == .error || assistant.stopReason == .aborted:
                // Raw error response bodies are not model context either.
                return (try? ConversationMessageSafety.forPersistence(message)) ?? message
            default:
                // In particular, leave Pi's compactionSummary custom messages
                // intact for its convertToLlm projection.
                return message
            }
        }
    }
}
