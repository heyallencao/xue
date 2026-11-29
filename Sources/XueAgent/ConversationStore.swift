import Foundation
import CoreFoundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueCore

/// Pi's native journal owns history; messages and compaction state are UI projections.
public struct AgentConversation: Identifiable, Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        case ready, running, interrupted, failed, stopped
    }

    public var id: UUID
    public var createdAt: Date
    public var updatedAt: Date
    public var status: Status
    public var messages: [AgentMessage]
    public var hasCompactedContext: Bool
    /// Nil is allowed only for a new empty conversation, before its first snapshot.
    public var piSessionJSONL: String?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        status: Status = .ready,
        piSessionJSONL: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.status = status
        self.messages = []
        self.hasCompactedContext = false
        self.piSessionJSONL = piSessionJSONL
    }

    public var visibleEntries: [ConversationVisibleEntry] {
        // Derive IDs from message content so steering insertions do not shift
        // every following row. A per-pass counter distinguishes duplicates.
        var duplicateCounts: [String: Int] = [:]
        return messages.compactMap { message in
            let role: ConversationVisibleEntry.Role
            let text: String
            var isError = false
            var isFailurePlaceholder = false
            switch message {
            case .user(let user):
                role = .user
                switch user.content {
                case .text(let value): text = value
                case .blocks(let blocks): text = ConversationMessageSafety.visibleText(blocks)
                }
            case .assistant(let assistant):
                role = .assistant
                isError = assistant.stopReason == .error || assistant.stopReason == .aborted
                isFailurePlaceholder = isError
                text = isError ? ConversationMessageSafety.failureText(assistant.stopReason)
                    : ConversationMessageSafety.visibleText(assistant.content)
            case .toolResult(let result):
                role = .tool
                isError = result.isError
                text = "\(result.toolName)：\(result.isError ? "未完成或结果未知" : "已返回结果")"
            case .custom(let custom):
                guard let partial = ConversationPartialReply.modelMessage(custom) else { return nil }
                role = .assistant
                isError = true
                text = ConversationMessageSafety.visibleText(partial.content)
            case .system:
                return nil
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let baseID = "\(id.uuidString)-\(message.timestamp)-\(role.rawValue)-\(text.count)"
            let duplicate = duplicateCounts[baseID, default: 0]
            duplicateCounts[baseID] = duplicate + 1
            return ConversationVisibleEntry(
                id: duplicate == 0 ? baseID : "\(baseID)#\(duplicate)", role: role, text: text,
                timestamp: Date(timeIntervalSince1970: Double(message.timestamp) / 1_000), isError: isError,
                isFailurePlaceholder: isFailurePlaceholder
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, updatedAt, status, piSessionJSONL
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        status = try values.decode(Status.self, forKey: .status)
        piSessionJSONL = try values.decode(String.self, forKey: .piSessionJSONL)
        messages = []
        hasCompactedContext = false
        // Keep the original journal until store recovery can atomically commit
        // any privacy cleanup. UI always projects its filtered native records.
        let projected = try normalized()
        messages = projected.messages
        hasCompactedContext = projected.hasCompactedContext
    }

    public func encode(to encoder: Encoder) throws {
        let record = try normalized()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(record.id, forKey: .id)
        try values.encode(record.createdAt, forKey: .createdAt)
        try values.encode(record.updatedAt, forKey: .updatedAt)
        try values.encode(record.status, forKey: .status)
        try values.encode(record.piSessionJSONL, forKey: .piSessionJSONL)
    }

    fileprivate func normalized() throws -> AgentConversation {
        guard createdAt.timeIntervalSince1970.isFinite, updatedAt.timeIntervalSince1970.isFinite else {
            throw ConversationStoreError.invalidTranscript
        }
        let journal = try PiConversationArchive.journal(for: self)
        let entries = try PiConversationArchive.validatedEntries(journal)
        var result = self
        result.piSessionJSONL = journal
        result.messages = PiConversationArchive.presentationMessages(manager: SessionManager.inMemory(entries: entries))
        result.hasCompactedContext = entries.contains { if case .entry(.compaction) = $0 { return true }; return false }
        return result
    }
}

public struct ConversationVisibleEntry: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable { case user, assistant, tool }
    public let id: String
    public let role: Role
    public let text: String
    public let timestamp: Date
    public let isError: Bool
    /// A fixed error placeholder, distinct from a preserved partial reply.
    public let isFailurePlaceholder: Bool
}

public enum ConversationStoreError: Error, Equatable, LocalizedError, Sendable {
    case corruptHistory
    case unsupportedSchemaVersion(Int)
    case historyRequiresExplicitClear
    case unsupportedCustomMessage
    case invalidTranscript
    case persistenceFailed

    public var errorDescription: String? {
        switch self {
        case .corruptHistory:
            "会话历史无法读取，原文件已保留。请显式清空历史后重试。"
        case .unsupportedSchemaVersion:
            "会话历史版本不受支持，原文件已保留。请使用兼容版本或显式清空历史。"
        case .historyRequiresExplicitClear:
            "会话历史已受保护，必须显式清空后才能保存。"
        case .unsupportedCustomMessage:
            "此会话包含不支持持久化的自定义消息。"
        case .invalidTranscript:
            "会话原生归档或元数据无效，历史未更新。"
        case .persistenceFailed:
            "会话历史写入失败，内存中的历史未更新。"
        }
    }
}

/// A single versioned index makes every mutation an atomic commit. A nil
/// directory is an explicitly in-memory store; no fallback silently loses data.
public actor ConversationStore {
    private struct Index: Codable {
        let schemaVersion: Int
        let conversations: [AgentConversation]
    }

    private static let schemaVersion = 2
    private var conversations: [AgentConversation] = []
    private let fileURL: URL?
    private let retention: HistoryRetention
    /// Unreadable or unsupported history remains untouched until deleteAll()
    /// succeeds. This is independent of all().isEmpty and persistenceError.
    public private(set) var requiresExplicitClear = false
    public private(set) var persistenceError: String?

    public init(directory: URL? = nil, retention: HistoryRetention = .standard) {
        self.fileURL = directory?.appendingPathComponent("conversations.json")
        self.retention = retention
        guard let fileURL else { return }
        do {
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return
            }
            // Reject unsupported versions before decoding records. No migration
            // or retention operation may change an unsupported source file.
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let versionNumber = root["schemaVersion"] as? NSNumber,
                  CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
                  versionNumber.doubleValue == Double(versionNumber.intValue) else {
                throw ConversationStoreError.corruptHistory
            }
            let version = versionNumber.intValue
            guard version == Self.schemaVersion else {
                throw ConversationStoreError.unsupportedSchemaVersion(version)
            }
            let index = try JSONDecoder().decode(Index.self, from: data)
            guard Set(index.conversations.map(\.id)).count == index.conversations.count else {
                throw ConversationStoreError.corruptHistory
            }
            // Running records are protected from retention before recovery marks them interrupted.
            let retained = Self.retaining(index.conversations, policy: retention)
            let recovered = try retained.map(Self.recover)
            let changed = retained.count != index.conversations.count
                || zip(retained, recovered).contains { before, after in
                    before.status != after.status || before.piSessionJSONL != after.piSessionJSONL
                }
            if changed {
                do {
                    try Self.write(recovered, to: fileURL)
                    conversations = recovered
                } catch {
                    // Failed cleanup keeps a safe view of every original record.
                    conversations = try index.conversations.map(Self.recover)
                    persistenceError = ConversationStoreError.persistenceFailed.localizedDescription
                }
            } else {
                conversations = recovered
            }
        } catch {
            requiresExplicitClear = true
            let failure = error as? ConversationStoreError ?? .corruptHistory
            persistenceError = failure.localizedDescription
        }
    }

    public func all() -> [AgentConversation] { Self.sorted(conversations) }
    public func load(id: UUID) -> AgentConversation? { conversations.first { $0.id == id } }

    public func save(_ conversation: AgentConversation) throws {
        do {
            try ensureWritable()
            // Normalize before retention so invalid native history cannot be
            // hidden by expiry, and commit the same journal/UI view in memory.
            let record = try conversation.normalized()
            var candidate = conversations.filter { $0.id != record.id }
            candidate.append(record)
            candidate = Self.retaining(candidate, policy: retention)
            try commit(candidate)
        } catch {
            record(error)
            throw error
        }
    }

    public func delete(id: UUID) throws {
        do {
            try ensureWritable()
            guard conversations.contains(where: { $0.id == id }) else { return }
            try commit(conversations.filter { $0.id != id })
        } catch {
            record(error)
            throw error
        }
    }

    /// This is the explicit recovery operation for corrupt or unsupported files.
    public func deleteAll() throws {
        do {
            try commit([], explicitlyClearing: true)
        } catch {
            record(error)
            throw error
        }
    }

    private func ensureWritable() throws {
        guard !requiresExplicitClear else { throw ConversationStoreError.historyRequiresExplicitClear }
    }

    private func commit(_ candidate: [AgentConversation], explicitlyClearing: Bool = false) throws {
        if !explicitlyClearing { try ensureWritable() }
        if let fileURL {
            do {
                try Self.write(candidate, to: fileURL)
            } catch let error as ConversationStoreError {
                throw error
            } catch {
                throw ConversationStoreError.persistenceFailed
            }
        } else {
            // In-memory stores enforce the same native-only persistence contract.
            _ = try JSONEncoder().encode(Index(schemaVersion: Self.schemaVersion, conversations: candidate))
        }
        conversations = candidate
        requiresExplicitClear = false
        persistenceError = nil
    }

    private func record(_ error: Error) {
        persistenceError = (error as? ConversationStoreError ?? .persistenceFailed).localizedDescription
    }

    private static func write(_ candidate: [AgentConversation], to fileURL: URL) throws {
        let data = try JSONEncoder().encode(Index(schemaVersion: schemaVersion, conversations: candidate))
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
        var protectedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedDirectory.setResourceValues(values)
        // The directory exclusion covers the index and atomic staging files.
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: fileURL, options: .atomic)
        #endif
    }

    private static func sorted(_ records: [AgentConversation]) -> [AgentConversation] {
        records.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    private static func retaining(_ records: [AgentConversation], policy: HistoryRetention) -> [AgentConversation] {
        let running = records.filter { $0.status == .running }
        let cutoff = policy.maxAgeDays.map { Date().addingTimeInterval(-Double(max(0, $0)) * 86_400) }
        let finished = sorted(records.filter { record in
            record.status != .running && (cutoff.map { record.updatedAt >= $0 } ?? true)
        })
        let available = max(0, max(0, policy.maxRecords) - running.count)
        return sorted(running + finished.prefix(available))
    }

    private static func recover(_ original: AgentConversation) throws -> AgentConversation {
        var result = try original.normalized()
        if result.status == .running { result.status = .interrupted }
        return result
    }
}

/// Shared privacy policy for native persistence and Pi compaction input.
enum ConversationMessageSafety {
    static let argumentsOmitted = "[设备参数已省略：不保存输入文本、目标或坐标；禁止从历史重放。]"
    static let deviceResultOmitted = "[设备结果已省略：未保存界面树、截图或敏感输入。恢复后必须重新观察并核对；不得重放历史操作。]"
    static let expiredObservation = "[旧设备结果已过期：树和图片不再发送。必须使用本轮新观察，禁止据此重放操作。]"
    static let imageOmitted = "[图片未保存；需要时请重新提供或重新观察。]"

    static func failureText(_ reason: StopReason) -> String {
        reason == .aborted ? "回复已停止。" : "模型请求失败，请检查连接后重试。"
    }

    static func visibleText(_ blocks: [ContentBlock]) -> String {
        blocks.compactMap { block -> String? in
            switch block {
            case .text(let text): return text.text
            case .image: return "[图片]"
            case .thinking, .toolCall: return nil
            }
        }.joined(separator: "\n")
    }

    static func forPersistence(_ message: AgentMessage) throws -> AgentMessage {
        switch message {
        case .custom(let custom):
            guard ConversationPartialReply.isSupported(custom) else {
                throw ConversationStoreError.unsupportedCustomMessage
            }
            return message
        case .system:
            return message
        case .user(var user):
            if case .blocks(let blocks) = user.content { user.content = .blocks(blocks.map(safeBlock)) }
            return .user(user)
        case .assistant(var assistant):
            let blocks = assistant.content.map(safeBlock)
            if assistant.stopReason == .error || assistant.stopReason == .aborted {
                // Pi never executes calls from an error/aborted assistant.
                // Stream fragments may not even have a complete name or ID.
                assistant.content = [.text(TextContent(text: failureText(assistant.stopReason)))]
            } else {
                assistant.content = blocks
            }
            assistant.errorMessage = nil
            assistant.diagnostics = nil
            assistant.deferred = nil
            assistant.rawStopReason = nil
            return .assistant(assistant)
        case .toolResult(var result):
            if result.toolName.hasPrefix("device_") {
                result.content = [.text(TextContent(text: deviceResultOmitted))]
                result.details = nil
                result.nestedCalls = nil
            } else {
                result.content = result.content.map(safeBlock)
                // Nested calls and details may contain raw non-model payloads.
                result.details = nil
                result.nestedCalls = nil
            }
            return .toolResult(result)
        }
    }

    private static func safeBlock(_ block: ContentBlock) -> ContentBlock {
        switch block {
        case .image:
            return .text(TextContent(text: imageOmitted))
        case .toolCall(let call) where call.name.hasPrefix("device_"):
            return .toolCall(ToolCall(id: call.id, name: call.name, arguments: ["_omitted": AnyCodable(argumentsOmitted)]))
        case .toolCall(var call):
            // The parser's error may contain the complete unparsed input.
            call.argumentsError = nil
            return .toolCall(call)
        default:
            return block
        }
    }

    static func redactCredentials(_ value: OrderedJSON) -> OrderedJSON {
        switch value {
        case .object(let members):
            return .object(members.map { key, value in
                let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
                let sensitive = ["apikey", "xapikey", "xgoogapikey", "authorization", "proxyauthorization",
                                 "headers", "httpheaders", "requestheaders", "responseheaders", "authorizationheader",
                                 "accesstoken", "refreshtoken", "bearertoken", "credential", "credentials",
                                 "password", "secret", "cookie", "setcookie"]
                    .contains(normalized)
                return (key, sensitive ? .string("[凭据或请求头已省略]") : redactCredentials(value))
            })
        case .array(let values): return .array(values.map(redactCredentials))
        default: return value
        }
    }

    static func forSummary(_ messages: [AgentMessage]) throws -> [AgentMessage] {
        // Restore whitelisted native partials as unfinished assistant prose
        // before privacy filtering; Pi's hook converter would make them users.
        let normalized = ConversationPartialReply.standardized(messages)
        return try normalized.map { message in
            let safe = try forPersistence(message)
            guard let standard = safe.asMessage else { throw ConversationStoreError.unsupportedCustomMessage }
            let ordered = redactCredentials(messageToOrderedJSON(standard))
            let json = ordered.serialized()
            guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let decoded = messageFromJSONObject(object, ordered: ordered) else {
                throw ConversationStoreError.invalidTranscript
            }
            return AgentMessage(decoded)
        }
    }
}
