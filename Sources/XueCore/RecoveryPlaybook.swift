import Foundation

/// Data-driven recovery playbook (R4): detect well-known recoverable screens
/// by accessibility-label matching and attach guidance to tool results.
/// Table-driven on purpose — adding a pattern is data, not executor changes.
/// Detection is advisory: the executor never auto-acts on a match.
public struct RecoveryPattern: Sendable, Equatable {
    public let id: String
    /// Lowercase substring keywords; any hit on a visible element label
    /// matches the pattern.
    public let labelKeywords: [String]
    /// Guidance handed to the model (and thus the user transcript).
    public let guidance: String

    public init(id: String, labelKeywords: [String], guidance: String) {
        self.id = id
        self.labelKeywords = labelKeywords
        self.guidance = guidance
    }
}

public enum RecoveryPlaybook {
    /// First match wins; order is priority.
    public static let defaultPatterns: [RecoveryPattern] = [
        RecoveryPattern(
            id: "system-permission",
            labelKeywords: ["允许", "不允许", "don't allow", "权限"],
            guidance: "检测到系统权限弹窗：需要该权限才能继续时点「允许」；非必需时点「不允许」并改用其他路径，不要反复重试被拒操作。"
        ),
        RecoveryPattern(
            id: "login-expired",
            labelKeywords: ["登录", "请登录", "log in", "sign in"],
            guidance: "登录态可能已过期：不要代填密码或验证码，先如实告知用户需要登录，或改用无需登录的路径。"
        ),
        RecoveryPattern(
            id: "network-error",
            labelKeywords: ["网络", "重试", "无连接", "network", "retry", "no connection", "offline"],
            guidance: "页面提示网络问题：可重试一次当前步骤；再次失败请如实报告网络受阻，不要连续重试。"
        ),
        RecoveryPattern(
            id: "promo-overlay",
            labelKeywords: ["关闭广告", "跳过广告", "广告", "跳过"],
            guidance: "疑似广告或推广弹层：优先点「关闭/跳过」回到主界面，不要与弹层内容交互。"
        ),
        RecoveryPattern(
            id: "rating-update",
            labelKeywords: ["评分", "以后再说", "稍后更新", "not now", "rate", "update available"],
            guidance: "疑似评分或更新弹窗：选「以后再说/稍后」类否定项继续原任务。"
        )
    ]

    /// Returns the first pattern whose keywords hit any visible element label
    /// (lowercase substring match), or nil when nothing matches.
    public static func match(
        observation: DeviceObservation,
        patterns: [RecoveryPattern] = RecoveryPlaybook.defaultPatterns
    ) -> RecoveryPattern? {
        let labels = observation.elements
            .filter { $0.visibility == .visible }
            .compactMap { ($0.label?.isEmpty == false ? $0.label : $0.value) }
            .map { $0.lowercased() }
        guard !labels.isEmpty else { return nil }
        for pattern in patterns {
            if labels.contains(where: { label in
                pattern.labelKeywords.contains { label.contains($0) }
            }) {
                return pattern
            }
        }
        return nil
    }
}
