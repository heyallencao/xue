import CoreFoundation
import Foundation
import PiSwiftAI
import PiSwiftAgent

/// First-party carrier for a reply that streamed partially before the run
/// terminated with an error or a stop. This is the only custom role the
/// conversation store ever persists or restores; any other custom message is
/// rejected outright. The payload carries nothing but the text that actually
/// streamed — never provider error bodies, diagnostics or tool calls, which
/// stay behind the fixed failure copy.
public enum ConversationPartialReply {
    public static let role = "xue.partialReply"

    /// Wraps streamed text for a terminal error/aborted assistant message.
    /// Returns nil for empty text so a bare failure keeps its fixed copy.
    public static func message(text: String, basedOn assistant: AssistantMessage) -> AgentCustomMessage? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return AgentCustomMessage(role: role, payload: AnyCodable(["text": text]), timestamp: assistant.timestamp)
    }

    /// Rebuilds the partial as a standard assistant message with `.length` so
    /// the model context and the summarizer see interrupted prose while the
    /// transcript stays valid for PiSwift. Returns nil outside the whitelist.
    public static func modelMessage(_ custom: AgentCustomMessage) -> AssistantMessage? {
        let text: String
        if isSupported(custom), let directText = Self.text(in: custom) {
            text = directText
        } else if let restoredText = nativeText(in: custom) {
            text = restoredText
        } else {
            return nil
        }
        return AssistantMessage(
            content: [.text(TextContent(text: text))],
            api: .openAICompletions, provider: "", model: "",
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .length, timestamp: custom.timestamp
        )
    }

    /// Pi's pinned native custom_message projection uses this exact envelope.
    /// Decode it strictly here: Pi's general hook decoder defaults malformed
    /// fields and its converter assigns hook content the user role.
    private static func nativeText(in custom: AgentCustomMessage) -> String? {
        guard custom.role == "hookMessage",
              let payload = custom.payload?.value as? [String: Any],
              Set(payload.keys) == ["customType", "display", "content"],
              payload["customType"] as? String == role,
              let display = payload["display"] as? NSNumber,
              CFGetTypeID(display) == CFBooleanGetTypeID(), display.boolValue,
              let text = payload["content"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func isSupported(_ custom: AgentCustomMessage) -> Bool {
        custom.role == role && Self.text(in: custom) != nil
    }

    /// Replaces whitelisted partials with standard assistant messages, leaving
    /// everything else untouched. Run before any boundary validation so the
    /// policy never sees custom roles.
    static func standardized(_ messages: [AgentMessage]) -> [AgentMessage] {
        messages.map { message in
            guard case .custom(let custom) = message, let assistant = modelMessage(custom) else { return message }
            return .assistant(assistant)
        }
    }

    /// Text carried by the first-party partial; persistence uses Pi's native
    /// custom_message envelope rather than a second message codec.
    static func text(in custom: AgentCustomMessage) -> String? {
        guard let text = (custom.payload?.value as? [String: Any])?["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
