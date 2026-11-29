import Foundation
import CoreFoundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent

/// Native Pi JSONL owns model history; AgentConversation.messages is a UI view.
/// This host supports one active branch, with Pi-owned compaction/context edits.
public enum PiConversationArchive {
    public static func entries(for conversation: AgentConversation) throws -> [FileEntry] {
        try validatedEntries(journal(for: conversation))
    }

    static func journal(for conversation: AgentConversation) throws -> String {
        if let journal = conversation.piSessionJSONL { return try filtered(journal) }
        // Only an unsaved empty conversation may lack a journal. UI messages
        // never reconstruct model history or create a replacement native tree.
        guard conversation.messages.isEmpty else { throw ConversationStoreError.invalidTranscript }
        return try snapshot(manager: SessionManager.inMemory())
    }

    public static func snapshot(
        manager: SessionManager, presentationTransform: ((AgentMessage) -> AgentMessage)? = nil
    ) throws -> String {
        try snapshotFrozen(freeze(manager), presentationTransform: presentationTransform)
    }

    // Read the live branch exactly once. All later traversals and callbacks use
    // this private value-seeded manager, which no producer can append to.
    private static func freeze(_ manager: SessionManager) throws -> SessionManager {
        guard let header = manager.getHeader() else { throw ConversationStoreError.invalidTranscript }
        let branch = manager.getBranch()
        return SessionManager.inMemory(header.cwd, entries: [.session(header)] + branch.map(FileEntry.entry))
    }

    private static func snapshotFrozen(
        _ manager: SessionManager, presentationTransform: ((AgentMessage) -> AgentMessage)?
    ) throws -> String {
        let native = try serializeSessionBranch(manager)
        var records = try records(native)
        let branch = manager.getBranch()
        guard records.count == branch.count + 1 else { throw ConversationStoreError.invalidTranscript }
        for (offset, entry) in branch.enumerated() {
            guard case .message(let item) = entry else { continue }
            let message = presentationTransform?(item.message) ?? item.message
            if case .custom(let partial) = message {
                guard ConversationPartialReply.isSupported(partial),
                      let text = ConversationPartialReply.text(in: partial) else { throw ConversationStoreError.unsupportedCustomMessage }
                // Pi's native custom_message codec restores this text through
                // its normal projection. No arbitrary custom payload persists.
                records[offset + 1] = .fromFoundation([
                    "type": "custom_message", "id": item.id, "parentId": item.parentId.map { $0 as Any } ?? NSNull(),
                    "timestamp": item.timestamp, "customType": ConversationPartialReply.role, "display": true, "content": text
                ])
            } else {
                records[offset + 1] = replacingJSONMembers(records[offset + 1], with: ["message": try safeMessage(message)])
            }
        }
        return try filtered(jsonl(records))
    }

    /// UI keeps original history before compaction. Pi context edits hide
    /// discarded attempts; preserved partial prose keeps its unfinished marker.
    public static func presentationMessages(
        manager: SessionManager, transform: ((AgentMessage) -> AgentMessage)? = nil
    ) -> [AgentMessage] {
        let branch = manager.getBranch()
        var edits: [String: ContextEditEntry] = [:]
        for entry in branch { if case .contextEdit(let edit) = entry { edits[edit.targetId] = edit } }
        return branch.flatMap { entry -> [AgentMessage] in
            switch entry {
            case .message(var item):
                item.message = transform?(item.message) ?? item.message
                if case .custom(let partial) = item.message, ConversationPartialReply.isSupported(partial) { return [item.message] }
                return projectContextEntry(.message(item), edits[item.id])
            case .customMessage(let item):
                guard item.customType == ConversationPartialReply.role, case .text(let text) = item.content else { return [] }
                let timestamp = date(item.timestamp).map { Int64($0.timeIntervalSince1970 * 1_000) } ?? 0
                return [.custom(AgentCustomMessage(role: ConversationPartialReply.role, payload: AnyCodable(["text": text]), timestamp: timestamp))]
            default: return []
            }
        }
    }

    public static func capture(
        _ manager: SessionManager, into conversation: inout AgentConversation,
        transform: (AgentMessage) -> AgentMessage = { $0 }
    ) throws {
        let frozen = try freeze(manager)
        try withoutActuallyEscaping(transform) { transform in
            let journal = try snapshotFrozen(frozen, presentationTransform: transform)
            let entries = try validatedEntries(journal)
            let messages = presentationMessages(manager: SessionManager.inMemory(entries: entries))
            conversation.messages = messages
            conversation.piSessionJSONL = journal
            conversation.hasCompactedContext = entries.contains { if case .entry(.compaction) = $0 { return true }; return false }
        }
    }

    /// Pi's parser intentionally skips malformed records and defaults fields.
    /// Require every line to survive its own native codec unchanged, then check
    /// the small host policy (schema, linear parents, references, custom data).
    public static func validatedEntries(_ jsonl: String) throws -> [FileEntry] {
        let original = try records(jsonl)
        let entries = parseSessionEntries(jsonl)
        guard let first = entries.first, case .session(let header) = first,
              original.count == entries.count, header.version == CURRENT_SESSION_VERSION,
              !header.id.isEmpty, date(header.timestamp) != nil,
              let rawHeader = try object(original[0]),
              Set(rawHeader.keys).isSubset(of: ["type", "version", "id", "timestamp", "cwd", "parentSession", "metadata"]),
              rawHeader["type"] as? String == "session", rawHeader["cwd"] is String,
              let version = rawHeader["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == Double(CURRENT_SESSION_VERSION),
              rawHeader["parentSession"] == nil || rawHeader["parentSession"] is String,
              rawHeader["metadata"] == nil || (rawHeader["metadata"] as? [String: Any])?.isEmpty == true else {
            throw ConversationStoreError.corruptHistory
        }
        var previous: String?
        var byID: [String: SessionEntry] = [:]
        for entry in entries.dropFirst() {
            guard case .entry(let item) = entry, !item.id.isEmpty, item.id != header.id,
                  byID[item.id] == nil, item.parentId == previous, date(item.timestamp) != nil else {
                throw ConversationStoreError.corruptHistory
            }
            switch item {
            case .custom: throw ConversationStoreError.unsupportedCustomMessage
            case .customMessage(let partial):
                guard partial.customType == ConversationPartialReply.role, partial.display,
                      partial.details == nil, case .text(let text) = partial.content,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ConversationStoreError.unsupportedCustomMessage
                }
            case .compaction(let compact):
                // Pi uses the compaction's own ID when all prior context was summarized.
                guard compact.firstKeptEntryId.isEmpty || compact.firstKeptEntryId == compact.id
                    || byID[compact.firstKeptEntryId] != nil else { throw ConversationStoreError.corruptHistory }
                try validateSummaryDetails(compact.details)
            case .branchSummary(let summary): try validateSummaryDetails(summary.details)
            case .contextEdit(let edit):
                guard let target = byID[edit.targetId] else { throw ConversationStoreError.corruptHistory }
                switch target {
                case .customMessage: break
                case .message(let message):
                    guard case .system = message.message else { break }
                    throw ConversationStoreError.corruptHistory
                default: throw ConversationStoreError.corruptHistory
                }
            case .label(let label):
                guard byID[label.targetId] != nil else { throw ConversationStoreError.corruptHistory }
            default: break
            }
            byID[item.id] = item
            previous = item.id
        }
        // Check parents before invoking getBranch inside Pi's serializer: a
        // corrupt parent cycle must be rejected without traversing it.
        let canonical = try records(serializeSessionBranch(SessionManager.inMemory(entries: entries)))
        guard canonical.count == original.count else { throw ConversationStoreError.corruptHistory }
        for index in original.indices.dropFirst() {
            guard try canonicalData(original[index]) == canonicalData(canonical[index]) else { throw ConversationStoreError.corruptHistory }
        }
        return entries
    }

    public static func filtered(_ jsonl: String) throws -> String {
        let entries = try validatedEntries(jsonl)
        var records = try records(jsonl)
        var byID: [String: SessionEntry] = [:]
        for (offset, entry) in entries.enumerated() {
            guard case .entry(let item) = entry else { continue }
            var replacements: [String: OrderedJSON] = [:]
            switch item {
            case .message(let message): replacements["message"] = try safeMessage(message.message)
            case .compaction(let compact):
                if let system = compact.systemMessage { replacements["systemMessage"] = try safeMessage(.system(system)) }
            case .contextEdit(let edit):
                if edit.replacement != nil, let target = byID[edit.targetId] {
                    if let message = projectContextEntry(target, edit).first, message.asMessage != nil {
                        guard let content = try safeMessage(message)["content"] else { throw ConversationStoreError.invalidTranscript }
                        replacements["replacement"] = .object([("content", content)])
                    } else if case .text(let text) = edit.replacement {
                        replacements["replacement"] = .object([("content", .string(text))])
                    } else { throw ConversationStoreError.unsupportedCustomMessage }
                }
            default: break
            }
            // Overwrite the whole message to remove diagnostics, raw arguments,
            // images and result metadata; never merge unsafe original fields.
            records[offset] = ConversationMessageSafety.redactCredentials(replacingJSONMembers(records[offset], with: replacements))
            byID[item.id] = item
        }
        let safe = self.jsonl(records)
        _ = try validatedEntries(safe)
        return safe
    }

    private static func safeMessage(_ message: AgentMessage) throws -> OrderedJSON {
        guard let safe = try ConversationMessageSafety.forPersistence(message).asMessage else { throw ConversationStoreError.unsupportedCustomMessage }
        return ConversationMessageSafety.redactCredentials(messageToOrderedJSON(safe))
    }
    private static func validateSummaryDetails(_ details: AnyCodable?) throws {
        guard let details else { return }
        guard let object = details.jsonValue as? [String: Any],
              Set(object.keys).isSubset(of: ["readFiles", "modifiedFiles"]),
              object.values.allSatisfy({ $0 is [String] }) else { throw ConversationStoreError.corruptHistory }
    }
    private static func records(_ jsonl: String) throws -> [OrderedJSON] {
        var lines = jsonl.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { throw ConversationStoreError.corruptHistory }
        do { return try lines.map { try OrderedJSON.parse(String($0)) } }
        catch { throw ConversationStoreError.corruptHistory }
    }
    private static func jsonl(_ records: [OrderedJSON]) -> String { records.map { $0.serialized() }.joined(separator: "\n") + "\n" }
    private static func object(_ value: OrderedJSON) throws -> [String: Any]? {
        try JSONSerialization.jsonObject(with: Data(value.serialized().utf8)) as? [String: Any]
    }
    private static func canonicalData(_ value: OrderedJSON) throws -> Data {
        guard let object = try object(value) else { throw ConversationStoreError.corruptHistory }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
    }
    private static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}
