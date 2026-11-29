import Foundation
import XueCore

// RecoveryPlaybook: data-driven detection of well-known recoverable screens
// (system dialogs, expired sessions, network errors, overlays) with guidance
// injected into tool results. Detection is accessibility-label matching only
// — no OCR, no pixel work.

private struct RecoveryCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func recoveryRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw RecoveryCheckFailure(description: message) }
}

private func recoveryObservation(labels: [String], app: String = "shop") -> DeviceObservation {
    DeviceObservation(
        deviceID: "phone", foregroundAppID: app, revision: 1, source: .accessibilityTree,
        elements: labels.enumerated().map { index, label in
            ObservedElement(identifier: "el\(index)", label: label, visibility: .visible)
        }
    )
}

func recoveryPlaybookMatchesKnownScreens() throws {
    for (labels, expectedID) in [
        (["允许", "不允许"], "system-permission"),
        (["Don't Allow", "OK"], "system-permission"),
        (["请登录", "密码"], "login-expired"),
        (["网络连接失败", "重试"], "network-error"),
        (["关闭广告", "跳过"], "promo-overlay"),
        (["为应用评分", "以后再说"], "rating-update")
    ] {
        let pattern = RecoveryPlaybook.match(observation: recoveryObservation(labels: labels))
        try recoveryRequire(pattern?.id == expectedID, "Expected \(expectedID) for \(labels), got \(pattern?.id ?? "none")")
        try recoveryRequire(!(pattern?.guidance.isEmpty ?? true), "A matched pattern lost its guidance")
    }
}

func recoveryPlaybookStaysSilentOnUnknownScreens() throws {
    try recoveryRequire(RecoveryPlaybook.match(observation: recoveryObservation(labels: ["普通内容", "确定"])) == nil,
                        "An unknown screen matched a pattern")
    try recoveryRequire(RecoveryPlaybook.match(observation: recoveryObservation(labels: [])) == nil,
                        "An empty screen matched a pattern")
}

func recoveryPlaybookFirstMatchWinsAndStaysExtensible() throws {
    // Overlapping keywords resolve by table order (permission dialogs outrank
    // generic overlays), and the table is data a caller can extend.
    let custom = RecoveryPattern(id: "custom-first", labelKeywords: ["允许"], guidance: "custom")
    var patterns = RecoveryPlaybook.defaultPatterns
    patterns.insert(custom, at: 0)
    let matched = RecoveryPlaybook.match(observation: recoveryObservation(labels: ["允许", "跳过"]), patterns: patterns)
    try recoveryRequire(matched?.id == "custom-first", "An extended table did not honor its order")
    let defaulted = RecoveryPlaybook.match(observation: recoveryObservation(labels: ["允许", "跳过"]))
    try recoveryRequire(defaulted?.id == "system-permission", "The default table order changed")
}
