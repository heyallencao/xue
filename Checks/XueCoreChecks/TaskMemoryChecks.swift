import Foundation
import XueCore

// TaskMemoryStore: on-device memory with priority injection, sensitive
// refusal, expiry, immediate deletion, corrupt-file degradation and a
// retention cap.

private struct MemoryCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func memoryRequire(_ condition: Bool, _ message: String) {
    if !condition { fatalError("memory check failed: \(message)") }
}

private func memoryDirectory(_ name: String) -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("xue-memory-checks-\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func taskMemorySavePersistsAndReadsBack() throws {
    let directory = memoryDirectory("persist")
    let store = TaskMemoryStore(directory: directory)
    let now = Date()
    _ = try store.save(kind: .preference, content: "奶茶三分糖", sourceSessionID: "sess-1", now: now)
    _ = try store.save(kind: .environment, content: "微信已登录", now: now)
    let reopened = TaskMemoryStore(directory: directory)
    let preferences = reopened.entries(kind: .preference, now: now)
    let environments = reopened.entries(kind: .environment, now: now)
    memoryRequire(preferences.count == 1 && preferences[0].content == "奶茶三分糖", "A saved preference was lost across reopen")
    memoryRequire(preferences[0].sourceSessionID == "sess-1", "The memory lost its source session")
    memoryRequire(environments.count == 1, "A saved environment fact was lost across reopen")
    memoryRequire(reopened.entries(now: now).count == 2, "Kind filtering broke the total count")
}

func taskMemoryRejectsSensitiveAndEmptyContent() throws {
    let store = TaskMemoryStore(directory: memoryDirectory("sensitive"))
    for content in ["用户密码是 123456", "我的 api key 是 sk-abcdef", "验证码 882233", "   "] {
        do {
            _ = try store.save(kind: .preference, content: content)
            throw MemoryCheckFailure(description: "Sensitive or empty memory was accepted: \(content)")
        } catch let error as TaskMemoryError {
            memoryRequire(error == .sensitiveContent || error == .emptyContent, "Unexpected memory error: \(error)")
        }
    }
    memoryRequire(store.entries().isEmpty, "A rejected memory still entered the store")
}

func taskMemoryInjectionOrdersByPriorityAndBudget() throws {
    let store = TaskMemoryStore(directory: memoryDirectory("injection"))
    let now = Date()
    _ = try store.save(kind: .environment, content: "微信已登录", now: now)
    _ = try store.save(kind: .preference, content: "常去虎扑看 NBA", now: now)
    _ = try store.save(kind: .template, content: "点外卖给家人", now: now)
    let text = store.injectionText(now: now)
    memoryRequire(text != nil, "A populated memory produced no injection text")
    let preferenceRange = text!.range(of: "常去虎扑看 NBA")!
    let templateRange = text!.range(of: "点外卖给家人")!
    let environmentRange = text!.range(of: "微信已登录")!
    memoryRequire(preferenceRange.lowerBound < templateRange.lowerBound && templateRange.lowerBound < environmentRange.lowerBound,
                  "Injection did not order preference → template → environment")
    memoryRequire(text!.contains("【记忆】"), "Injection lost its header")

    // Budget: a preference too large to fit is dropped, smaller ones remain.
    let big = TaskMemoryStore(directory: memoryDirectory("budget"))
    _ = try big.save(kind: .preference, content: String(repeating: "长", count: 1480), now: now)
    _ = try big.save(kind: .preference, content: "短的偏好", now: now)
    let budgeted = big.injectionText(now: now)
    memoryRequire(budgeted?.contains("短的偏好") == true, "Budget injection dropped a fitting entry")
    memoryRequire(budgeted?.contains(String(repeating: "长", count: 1480)) != true, "Budget injection exceeded the token budget")
}

func taskMemoryInjectionSortsByTaskRelevance() throws {
    // Entries sharing character bigrams with the task come first inside their
    // kind; the outer kind priority (preference → template → environment) is
    // untouched.
    let store = TaskMemoryStore(directory: memoryDirectory("relevance"))
    let now = Date()
    _ = try store.save(kind: .preference, content: "奶茶要三分糖少冰", now: now)
    _ = try store.save(kind: .preference, content: "常去虎扑看 NBA 篮球话题", now: now)
    let text = store.injectionText(now: now, relevantTo: "去虎扑看今天的篮球赛程")
    memoryRequire(text?.contains("常去虎扑看 NBA 篮球话题") == true, "Relevant entry missing")
    let hupuRange = text!.range(of: "常去虎扑看 NBA 篮球话题")!
    let milkRange = text!.range(of: "奶茶要三分糖少冰")!
    memoryRequire(hupuRange.lowerBound < milkRange.lowerBound, "The task-relevant entry did not sort first")
    // No task: stable insertion order.
    let plain = store.injectionText(now: now)
    let milkPlain = plain!.range(of: "奶茶要三分糖少冰")!
    let hupuPlain = plain!.range(of: "常去虎扑看 NBA 篮球话题")!
    memoryRequire(milkPlain.lowerBound < hupuPlain.lowerBound, "Without a task the insertion order changed")
}

func taskMemoryEnvironmentExpiresAfterThreeDays() throws {
    let store = TaskMemoryStore(directory: memoryDirectory("expiry"))
    let now = Date()
    _ = try store.save(kind: .environment, content: "微信已登录", now: now)
    _ = try store.save(kind: .preference, content: "奶茶三分糖", now: now)
    let before = now.addingTimeInterval(2 * 24 * 3600)
    memoryRequire(store.entries(now: before).count == 2, "A live environment fact expired early")
    let later = now.addingTimeInterval(4 * 24 * 3600)
    memoryRequire(store.entries(now: later).count == 1, "An expired environment fact survived")
    memoryRequire(store.entries(now: later).first?.kind == .preference, "The wrong entry expired")
}

func taskMemoryDeleteTakesEffectImmediatelyAndCorruptDegrades() throws {
    let directory = memoryDirectory("delete")
    let store = TaskMemoryStore(directory: directory)
    let now = Date()
    let kept = try store.save(kind: .preference, content: "保留的偏好", now: now)
    let removed = try store.save(kind: .preference, content: "删除的偏好", now: now)
    store.delete(id: removed.id)
    memoryRequire(store.entries(now: now).count == 1 && store.entries(now: now)[0].id == kept.id, "Deletion did not take effect immediately")
    let reopened = TaskMemoryStore(directory: directory)
    memoryRequire(reopened.entries(now: now).count == 1, "Deletion was not persisted")

    store.deleteAll()
    memoryRequire(store.entries(now: now).isEmpty, "deleteAll left entries behind")

    let corrupt = memoryDirectory("corrupt")
    try Data("THIS IS NOT JSON{{{".utf8).write(to: corrupt.appendingPathComponent("memory.json"))
    let degraded = TaskMemoryStore(directory: corrupt)
    memoryRequire(degraded.entries(now: now).isEmpty, "A corrupt memory file did not degrade to empty")
    _ = try degraded.save(kind: .preference, content: "损坏后仍可写入", now: now)
    memoryRequire(degraded.entries(now: now).count == 1, "A degraded store rejected new saves")
}

func taskMemoryRetentionCapEvictsOldest() throws {
    let store = TaskMemoryStore(directory: memoryDirectory("cap"))
    let base = Date(timeIntervalSince1970: 0)
    for index in 0..<(TaskMemoryStore.retentionCap + 10) {
        _ = try store.save(kind: .preference, content: "条目-\(index)", now: base.addingTimeInterval(TimeInterval(index)))
    }
    let all = store.entries(now: base.addingTimeInterval(100_000))
    memoryRequire(all.count == TaskMemoryStore.retentionCap, "Retention cap was not enforced: \(all.count)")
    memoryRequire(all.first?.content == "条目-10", "The cap did not evict the oldest entries first")
}
