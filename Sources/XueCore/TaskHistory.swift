import Foundation

/// Final status of a text task. Achieved / not achieved / unconfirmed follow
/// §3.4; the remaining states explain why the task stopped without producing a
/// verifiable goal result.
public enum TaskFinishStatus: Equatable, Codable, Sendable {
    case completed
    case notAchieved(reason: String)
    case unconfirmed(reason: String)
    case rejected(reason: String)
    case stopped(reason: String)
    case budgetExhausted(reason: String)
}

/// Concise step record. Persisted action summaries keep only the action
/// category and typed-text character count, omitting model-selected targets.
public struct TaskStepRecord: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let index: Int
    public let actionSummary: String
    public let deliverySummary: String?
    public let outcomeSummary: String

    public init(index: Int, actionSummary: String, deliverySummary: String?, outcomeSummary: String) {
        self.id = UUID()
        self.index = index
        self.actionSummary = actionSummary
        self.deliverySummary = deliverySummary
        self.outcomeSummary = outcomeSummary
    }
}

public struct TaskRecord: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    /// Retained for identifying the history entry; text entered into target-app fields is excluded from step summaries.
    public let taskDescription: String
    public let startedAt: Date
    public let status: TaskFinishStatus
    public let steps: [TaskStepRecord]

    public init(taskDescription: String, startedAt: Date, status: TaskFinishStatus, steps: [TaskStepRecord]) {
        self.id = UUID()
        self.taskDescription = taskDescription
        self.startedAt = startedAt
        self.status = status
        self.steps = steps
    }
}

/// Concise action summaries. Approval summaries can identify a selected target;
/// persisted history uses `historySummary` and omits model-selected identifiers.
/// Neither summary includes raw text input, credentials, or observation dumps.
public enum ActionSummarizer {
    public static func summary(for action: Action) -> String {
        switch action.kind {
        case let .openApp(bundleID):
            return "打开 App \(bundleID)"
        case let .tap(elementID):
            return "点击 \(elementID)"
        case let .tapCoordinate(x, y):
            let sx = x.isFinite ? String(format: "%.0f", x) : "?"
            let sy = y.isFinite ? String(format: "%.0f", y) : "?"
            return "点击坐标 (\(sx), \(sy))"
        case let .tapText(text, exact):
            return "点击文本\(exact ? "（精确匹配）" : "")（\(text.count) 字符）"
        case .goBack:
            return "返回上一页"
        case let .enterText(elementID, text):
            return "在 \(elementID) 输入文本（\(text.count) 字符）"
        case let .pressKey(key):
            return "按键 \(key)"
        case let .scroll(direction, amount):
            return "滚动 \(direction.rawValue)（\(String(format: "%.1f", amount))）"
        case let .swipe(from, to):
            return "滑动 (\(Int(from.x)), \(Int(from.y))) → (\(Int(to.x)), \(Int(to.y)))"
        }
    }

    /// History keeps the action category and text length without model-selected
    /// identifiers, labels, key names, or field contents.
    public static func historySummary(for action: Action) -> String {
        switch action.kind {
        case .openApp:
            return "打开 App"
        case .tap:
            return "点击界面元素"
        case .tapCoordinate:
            return "点击坐标"
        case let .tapText(_, exact):
            return exact ? "点击文本（精确匹配）" : "点击文本"
        case .goBack:
            return "返回上一页"
        case let .enterText(_, text):
            return "输入文本（\(text.count) 字符）"
        case .pressKey:
            return "按键"
        case .scroll(let direction, _):
            return "向\(direction.rawValue)滚动"
        case .swipe:
            return "滑动"
        }
    }

    /// Human-readable approval target (B5): element label with a short
    /// identifier when available, so a changed semantic target is still
    /// visible to the user. The semantic fingerprint stays internal to the
    /// approval binding.
    public static func targetDisplay(for action: Action, in observation: DeviceObservation) -> String {
        func elementDisplay(_ id: String, role: String) -> String {
            let element = observation.elements.first { $0.identifier == id }
            let candidates = [element?.label, element?.value].compactMap { $0 }
            if let name = candidates.first(where: { !$0.isEmpty }) {
                return "「\(name)」（元素 \(id)）"
            }
            return "\(role) \(id)"
        }
        switch action.kind {
        case .tap(let elementID):
            return elementDisplay(elementID, role: "元素")
        case let .enterText(elementID, _):
            return elementDisplay(elementID, role: "输入框")
        case let .openApp(bundleID):
            return "App \(bundleID)"
        case let .tapCoordinate(x, y):
            return "屏幕坐标 (\(Int(x)), \(Int(y)))"
        case let .tapText(text, exact):
            return "文本「\(text)」\(exact ? "（精确）" : "")"
        case .goBack:
            return "返回上一页"
        case let .pressKey(key):
            return "按键 \(key)"
        case .scroll, .swipe:
            return summary(for: action)
        }
    }

    /// Trusted semantic fingerprint of the target the action addresses. It is
    /// derived from the action kind plus observation evidence (identifier,
    /// label, key parameters) — never from model-supplied text alone.
    public static func targetFingerprint(for action: Action, in observation: DeviceObservation) -> String {
        switch action.kind {
        case .openApp(let bundleID):
            return "openApp:\(bundleID):\(observation.foregroundAppID)"
        case .tap(let elementID):
            let element = observation.elements.first { $0.identifier == elementID }
            return "tap:\(elementID):\(element?.label ?? "-")"
        case let .tapCoordinate(x, y):
            return "tapXY:\(observation.foregroundAppID):\(String(format: "%.0f", x)),\(String(format: "%.0f", y))"
        case let .tapText(text, exact):
            return "tapText:\(exact ? "=" : "~")\(text.count)B:\(observation.foregroundAppID)"
        case .goBack:
            return "goBack:\(observation.foregroundAppID)"
        case let .enterText(elementID, _):
            let element = observation.elements.first { $0.identifier == elementID }
            return "enter:\(elementID):\(element?.label ?? "-")"
        case let .pressKey(key):
            return "key:\(key):\(observation.foregroundAppID)"
        case let .scroll(direction, _):
            return "scroll:\(direction.rawValue):\(observation.foregroundAppID)"
        case let .swipe(from, to):
            return "swipe:\(String(format: "%.0f", from.x)),\(String(format: "%.0f", from.y))→\(String(format: "%.0f", to.x)),\(String(format: "%.0f", to.y)):\(observation.foregroundAppID)"
        }
    }
}

public enum DeliverySummarizer {
    public static func summary(for delivery: Delivery) -> String {
        switch delivery {
        case .notSent: "未发送"
        case .sent: "已发送"
        case .unknown: "发送状态未知"
        }
    }
}

/// Retention policy for persisted history (§3.4): keep a bounded number of
/// recent records and drop records older than the configured age.
public struct HistoryRetention: Equatable, Sendable {
    public let maxRecords: Int
    public let maxAgeDays: Int?

    public init(maxRecords: Int, maxAgeDays: Int? = nil) {
        self.maxRecords = maxRecords
        self.maxAgeDays = maxAgeDays
    }

    /// Default policy: keep the 50 most recent records for at most 30 days.
    public static let standard = HistoryRetention(maxRecords: 50, maxAgeDays: 30)
}

/// In-memory history store with optional JSON file persistence. Records stay
/// on the phone; mutations update memory only after persistence succeeds. The
/// task description is retained; action summaries omit text entered into
/// target-app fields.
public actor TaskHistoryStore {
    private var records: [TaskRecord] = []
    private let fileURL: URL?
    private let retention: HistoryRetention?
    /// Set when the latest load or write failed; the in-memory state stays valid.
    public private(set) var lastPersistenceError: String?

    public init() {
        self.fileURL = nil
        self.retention = nil
    }

    /// Loads existing records from `<directory>/task-history.json` (missing
    /// file starts empty) and applies the retention policy immediately.
    public init(directory: URL, retention: HistoryRetention) {
        let url = directory.appendingPathComponent("task-history.json")
        self.fileURL = url
        self.retention = retention
        var loaded: [TaskRecord] = []
        var persistenceError: String?
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                loaded = try JSONDecoder().decode([TaskRecord].self, from: data)
            } catch {
                // A corrupt or unreadable file never blocks the app; history
                // starts empty and the failure is reported instead of hidden.
                persistenceError = "历史文件读取失败，已从空历史开始：\(error)"
                loaded = []
            }
        }
        self.records = Self.applying(retention, to: loaded)
        self.lastPersistenceError = persistenceError
        if persistenceError == nil {
            lastPersistenceError = Self.write(records, to: url)
        }
    }

    @discardableResult
    public func add(_ record: TaskRecord) -> Bool {
        var updatedRecords = records
        updatedRecords.insert(record, at: 0)
        if let retention {
            updatedRecords = Self.applying(retention, to: updatedRecords)
        }
        // A failed write must never silently drop a finished task: keep the
        // record in memory either way, mark it as not yet on file on failure,
        // and let the next successful write clear the mark.
        records = updatedRecords
        guard persist(updatedRecords) else {
            unpersistedRecordIDs.insert(record.id)
            lastPersistenceError = "任务记录写入失败，记录仍保留在本机列表（未保存到文件）：\(lastPersistenceError ?? "未知错误")"
            return false
        }
        unpersistedRecordIDs.removeAll()
        return true
    }

    /// IDs of records held only in memory because their write failed; the
    /// history page marks them so a lost write is visible, never silent.
    public private(set) var unpersistedRecordIDs: Set<UUID> = []

    public func allRecords() -> [TaskRecord] {
        records
    }

    @discardableResult
    public func delete(id: UUID) -> Bool {
        let updatedRecords = records.filter { $0.id != id }
        guard updatedRecords.count != records.count else { return true }
        guard persist(updatedRecords) else {
            if let error = lastPersistenceError {
                lastPersistenceError = "删除历史记录失败，记录仍保留：\(error)"
            }
            return false
        }
        // persist wrote ALL in-memory records (including earlier write
        // failures) to the file; the not-saved marks would now lie.
        records = updatedRecords
        unpersistedRecordIDs.removeAll()
        return true
    }

    public func deleteAll() {
        guard persist([]) else { return }
        records = []
        unpersistedRecordIDs.removeAll()
    }

    private func persist(_ updatedRecords: [TaskRecord]) -> Bool {
        guard let fileURL else {
            lastPersistenceError = nil
            return true
        }
        lastPersistenceError = Self.write(updatedRecords, to: fileURL)
        return lastPersistenceError == nil
    }

    private nonisolated static func write(_ records: [TaskRecord], to fileURL: URL) -> String? {
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: fileURL, options: .atomic)
            return nil
        } catch {
            return "历史文件写入失败：\(error)"
        }
    }

    private static func applying(_ retention: HistoryRetention, to records: [TaskRecord]) -> [TaskRecord] {
        var result = records
        if let maxAgeDays = retention.maxAgeDays {
            let cutoff = Date().addingTimeInterval(-Double(maxAgeDays) * 86_400)
            result.removeAll { $0.startedAt < cutoff }
        }
        if result.count > retention.maxRecords {
            result = Array(result.prefix(retention.maxRecords))
        }
        return result
    }
}
