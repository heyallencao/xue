import Foundation

/// Long-term task memory (F1): three entry kinds stored on-device, injected
/// into the model context at run start within a hard budget.
///
/// - preference: habits the user stated ("奶茶三分糖").
/// - template: parameterized successful-task references (F6 builds on this).
/// - environment: observed device facts ("微信已登录"), expiring after
///   `environmentLifetime` because login states drift.
///
/// Storage: one JSON file, complete file protection, excluded from backups,
/// retention-capped FIFO. A corrupt file degrades to an empty memory instead
/// of failing the run. Sensitive content (credentials/passwords) is refused
/// at save time via the same classifier the request pipeline uses — memory
/// never becomes a side channel for secrets.
public struct MemoryEntry: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case preference
        case template
        case environment
    }

    public let id: UUID
    public let kind: Kind
    public let content: String
    public let createdAt: Date
    public let sourceSessionID: String?

    public init(id: UUID = UUID(), kind: Kind, content: String, createdAt: Date, sourceSessionID: String? = nil) {
        self.id = id
        self.kind = kind
        self.content = content
        self.createdAt = createdAt
        self.sourceSessionID = sourceSessionID
    }
}

public enum TaskMemoryError: Error, Equatable {
    case sensitiveContent
    case emptyContent
}

public final class TaskMemoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [MemoryEntry]
    private let fileURL: URL

    /// FIFO cap: memory is a working aid, not an archive.
    public static let retentionCap = 200
    public static let environmentLifetime: TimeInterval = 3 * 24 * 3600
    /// Injection budget in tokens; the estimate counts characters, a
    /// deliberate upper bound for CJK-heavy content (≤1 token per character).
    public static let injectionTokenBudget = 1500
    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter
    }()

    public init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("memory.json")
        entries = Self.load(fileURL: fileURL)
    }

    private static func load(fileURL: URL) -> [MemoryEntry] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return [] }
        // A corrupt memory file degrades to an empty memory: the run must
        // never fail because an optional aid broke.
        guard let decoded = try? JSONDecoder().decode([MemoryEntry].self, from: data) else { return [] }
        return decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        // Complete file protection and backup exclusion, mirroring the
        // conversation store: memory must never enter device backups. The
        // write option itself stays cross-platform (.completeFileProtection
        // is iOS-only and would fail the whole write on macOS).
        try? data.write(to: fileURL, options: .atomic)
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: fileURL.path)
        var protectedURL = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? protectedURL.setResourceValues(values)
        #endif
    }

    /// Saves one entry. Sensitive or empty content is rejected — the caller
    /// (tool layer) surfaces a recoverable refusal to the model.
    @discardableResult
    public func save(kind: MemoryEntry.Kind, content: String, sourceSessionID: String? = nil, now: Date = Date()) throws -> MemoryEntry {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaskMemoryError.emptyContent }
        // Reuse the request pipeline's classifier: scan the content the same
        // way an observed element value would be scanned. The classifier's
        // keywords target element labels; plain text gets a small
        // supplement for words that only appear in free text (验证码).
        let findings = SensitiveContentClassifier().findings(in: [
            ObservedElement(identifier: "memory-content", value: trimmed)
        ])
        let lowered = trimmed.lowercased()
        let textOnlySensitive = ["验证码", "短信验证码"].contains { lowered.contains($0) }
        guard findings.isEmpty && !textOnlySensitive else { throw TaskMemoryError.sensitiveContent }

        lock.lock()
        defer { lock.unlock() }
        let entry = MemoryEntry(kind: kind, content: trimmed, createdAt: now, sourceSessionID: sourceSessionID)
        entries.append(entry)
        if entries.count > Self.retentionCap {
            entries.removeFirst(entries.count - Self.retentionCap)
        }
        persist()
        return entry
    }

    /// All non-expired entries, optionally filtered by kind, oldest first.
    public func entries(kind: MemoryEntry.Kind? = nil, now: Date = Date()) -> [MemoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return liveEntries(now: now).filter { kind == nil || $0.kind == kind }
    }

    public func delete(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.id == id }
        persist()
    }

    public func deleteAll(kind: MemoryEntry.Kind? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let kind {
            entries.removeAll { $0.kind == kind }
        } else {
            entries.removeAll()
        }
        persist()
    }

    /// Builds the model-facing memory block. Kind priority (preference →
    /// template → environment) stays the outer order; inside a kind, entries
    /// relevant to the task description come first (character-bigram overlap,
    /// a cheap local score — no model call, no network). Stops before the
    /// token budget (estimated as characters). Returns nil when there is
    /// nothing to say.
    public func injectionText(now: Date = Date(), relevantTo taskDescription: String? = nil) -> String? {
        let order: [MemoryEntry.Kind] = [.preference, .template, .environment]
        let kindLabels: [MemoryEntry.Kind: String] = [.preference: "偏好", .template: "模板", .environment: "环境"]
        var lines: [String] = []
        var used = 0
        let header = "【记忆】以下是关于用户的长期记忆，规划与回答时参考："
        used += header.count
        for kind in order {
            let kindEntries = entries(kind: kind, now: now)
            let sorted = Self.sortByRelevance(kindEntries, taskDescription: taskDescription)
            for entry in sorted {
                var line = "• [\(kindLabels[kind] ?? kind.rawValue)] \(entry.content)"
                if kind == .environment, entry.createdAt < now {
                    line += "（截至 \(Self.shortDateFormatter.string(from: entry.createdAt))）"
                }
                // An entry that does not fit is skipped, not fatal: smaller
                // entries still deserve their budget.
                if used + line.count > Self.injectionTokenBudget { continue }
                used += line.count
                lines.append(line)
            }
        }
        return joined(header: header, lines: lines)
    }

    /// Inside one kind, entries sharing character bigrams with the task come
    /// first. Stable and cheap: no model call, deterministic order for tests.
    static func sortByRelevance(_ entries: [MemoryEntry], taskDescription: String?) -> [MemoryEntry] {
        guard let taskDescription, !taskDescription.isEmpty else { return entries }
        let taskBigrams = Set(Self.bigrams(taskDescription))
        guard !taskBigrams.isEmpty else { return entries }
        func score(_ entry: MemoryEntry) -> Int {
            Set(Self.bigrams(entry.content)).intersection(taskBigrams).count
        }
        return entries.enumerated()
            .sorted { lhs, rhs in
                let ls = score(lhs.element), rs = score(rhs.element)
                return ls == rs ? lhs.offset < rhs.offset : ls > rs
            }
            .map { $0.element }
    }

    static func bigrams(_ text: String) -> [String] {
        let characters = Array(text.lowercased())
        guard characters.count > 1 else { return characters.isEmpty ? [] : [String(characters)] }
        return (0...(characters.count - 2)).map { String(characters[$0...($0 + 1)]) }
    }

    private func joined(header: String, lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        return ([header] + lines).joined(separator: "\n")
    }

    private func liveEntries(now: Date) -> [MemoryEntry] {
        var result: [MemoryEntry] = []
        var changed = false
        for entry in entries {
            if entry.kind == .environment, entry.createdAt.addingTimeInterval(Self.environmentLifetime) < now {
                changed = true
                continue
            }
            result.append(entry)
        }
        if changed {
            entries = result
            persist()
        }
        return result
    }
}
