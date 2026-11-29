import Foundation

/// Shared classification of irreversible/outward-facing action targets.
///
/// Two word lists with different jobs:
/// - `confirmationLabels`: everything an authorizer must double-check with
///   the user (confirmation *and* destruction *and* social-commit words).
/// - `strongIrreversibleLabels`: the subset that spends, sends or destroys.
///   The executor refuses to deliver these without an L2 (element value)
///   verification plan, independently of any approval policy.
public enum IrreversibleActionClassifier {
    public static let confirmationLabels: [String] = [
        "发送", "发布", "发表", "提交", "付款", "支付", "购买", "下单", "结算", "转账", "充值", "订阅",
        "删除", "清空", "移除", "卸载", "重置", "退出登录", "注销", "修改", "保存", "授权", "允许", "同意", "确认", "确定", "完成", "好", "关注", "点赞", "分享", "转发", "举报", "拉黑", "投票", "打赏",
        "send", "post", "publish", "submit", "pay", "buy", "purchase", "checkout", "transfer", "subscribe",
        "delete", "remove", "erase", "reset", "sign out", "log out", "save", "allow", "authorize", "confirm", "done", "follow", "share", "repost", "report", "block", "vote"
    ]

    public static let strongIrreversibleLabels: [String] = [
        "发送", "发布", "发表", "提交", "付款", "支付", "购买", "下单", "结算", "转账", "充值", "订阅",
        "删除", "清空", "移除", "卸载", "重置", "退出登录", "注销",
        "send", "post", "publish", "submit", "pay", "buy", "purchase", "checkout", "transfer", "subscribe",
        "delete", "remove", "erase", "reset", "sign out", "log out"
    ]

    /// The authorizer's dismissal list; matched before confirmations because
    /// "不允许" contains "允许" and dismissing commits nothing.
    public static let dismissalLabels: [String] = [
        "不允许", "不同意", "不保存", "不发送", "不接受", "暂不", "以后再说", "稍后再说", "稍后", "取消", "忽略", "拒绝",
        "don't allow", "don't send", "not now", "cancel", "dismiss", "ignore", "reject", "no thanks", "later", "decline", "deny"
    ]

    /// True when the tap target's label hits the strong irreversible list.
    /// Navigation actions are never classified; a coordinate tap is
    /// classified through the identified target it lands on.
    public static func isIrreversible(_ action: Action, in observation: DeviceObservation) -> Bool {
        let labels: [String]
        switch action.kind {
        case let .tap(identifier):
            labels = [targetLabel(identifier: identifier, in: observation)].compactMap { $0 }
        case let .tapCoordinate(x, y):
            let widthLimit: Double = 240
            let heightLimit: Double = 120
            labels = observation.elements.filter { element in
                guard let frame = element.frame, frame.width > 0, frame.height > 0,
                      frame.width <= widthLimit, frame.height <= heightLimit else { return false }
                return x >= frame.x && x < frame.x + frame.width && y >= frame.y && y < frame.y + frame.height
            }.compactMap { ($0.label?.isEmpty == false ? $0.label : $0.value) }
        default:
            return false
        }
        return labels.contains { label in
            let text = label.lowercased()
            // Dismissal buttons commit nothing even when their label contains
            // a strong word: "不发送" contains "发送", "取消购买" contains
            // "购买".
            if dismissalLabels.contains(where: { text.contains($0) }) { return false }
            return strongIrreversibleLabels.contains { text.contains($0) }
        }
    }

    private static func targetLabel(identifier: String, in observation: DeviceObservation) -> String? {
        guard let target = observation.elements.first(where: { $0.identifier == identifier }) else { return nil }
        return (target.label?.isEmpty == false ? target.label : target.value)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public extension GoalExpectation.Condition {
    /// L2+ evidence: an assertion on element *state* (accessibility value) or
    /// an L3 effect diff against the pre-action baseline. Visibility and
    /// foreground checks are L1 existence evidence and cannot satisfy the
    /// irreversible-action verification gate.
    var isStateLevel: Bool {
        if case .elementValueEquals = self { return true }
        if case .elementSignatureGained = self { return true }
        return false
    }
}
