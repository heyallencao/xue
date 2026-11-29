import Foundation
import XueCore

// IrreversibleActionClassifier: the strong-irreversibility word list and the
// L2 (state-level) verification-plan gate shared by the authorizer word list
// and the executor's pre-execution check.

private struct IrreversibleCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func irreversibleRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw IrreversibleCheckFailure(description: message) }
}

private func irreversibleObservation(label: String) -> DeviceObservation {
    DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 1, source: .accessibilityTree,
        elements: [ObservedElement(identifier: "target", label: label, visibility: .visible)]
    )
}

func irreversibleClassifierMatchesStrongLabelsOnly() throws {
    // Strong irreversible labels (spend/send/destroy/logout) are matched in
    // both languages regardless of case.
    for label in ["发送", "支付", "删除", "退出登录", "下单", "Send", "PAY", "Delete", "Sign Out"] {
        let observation = irreversibleObservation(label: label)
        try irreversibleRequire(
            IrreversibleActionClassifier.isIrreversible(Action(kind: .tap(elementID: "target")), in: observation),
            "Strong irreversible label was not classified: \(label)"
        )
    }
    // Dismissals and weak confirmation words never count: dismissing a dialog
    // commits nothing, and saving/following is reversible in product terms.
    for label in ["不允许", "取消", "以后再说", "Cancel", "保存", "关注", "点赞", "分享", "确认", "好", "不发送", "取消购买", "Don't send"] {
        let observation = irreversibleObservation(label: label)
        try irreversibleRequire(
            !IrreversibleActionClassifier.isIrreversible(Action(kind: .tap(elementID: "target")), in: observation),
            "Weak or dismissal label was classified irreversible: \(label)"
        )
    }
    try irreversibleRequire(
        !IrreversibleActionClassifier.isIrreversible(
            Action(kind: .tap(elementID: "target")), in: irreversibleObservation(label: "普通内容")
        ),
        "A neutral label was classified irreversible"
    )
    try irreversibleRequire(
        !IrreversibleActionClassifier.isIrreversible(
            Action(kind: .scroll(direction: .down, amount: 0.5)), in: irreversibleObservation(label: "发送")
        ),
        "Navigation actions are not subject to the classifier"
    )
}

func irreversibleClassifierResolvesCoordinateTargets() throws {
    // A coordinate tap is classified through the identified target it lands
    // on, mirroring the authorizer's coordinate policy.
    let observation = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 1, source: .accessibilityTree,
        elements: [
            ObservedElement(
                identifier: "send", label: "发送",
                frame: ElementFrame(x: 10, y: 10, width: 100, height: 40), visibility: .visible
            ),
            ObservedElement(
                identifier: "other", label: "取消",
                frame: ElementFrame(x: 200, y: 10, width: 100, height: 40), visibility: .visible
            )
        ]
    )
    try irreversibleRequire(
        IrreversibleActionClassifier.isIrreversible(Action(kind: .tapCoordinate(x: 20, y: 20)), in: observation),
        "A coordinate tap on a send button was not classified irreversible"
    )
    try irreversibleRequire(
        !IrreversibleActionClassifier.isIrreversible(Action(kind: .tapCoordinate(x: 210, y: 20)), in: observation),
        "A coordinate tap on a cancel button was classified irreversible"
    )
}

func stateLevelExpectationIsRecognized() throws {
    // L2+ means an element value assertion; visibility and foreground checks
    // are L1 evidence and cannot satisfy the irreversible-action gate.
    let value = GoalExpectation(
        description: "MODEL-EXPECTATION-DESCRIPTION",
        condition: .elementValueEquals(appID: "shop", elementID: "target", expectedValue: "已发送")
    )
    try irreversibleRequire(value.condition.isStateLevel, "A value assertion was not recognized as state-level")
    let visible = GoalExpectation(
        description: "MODEL-EXPECTATION-DESCRIPTION",
        condition: .elementIsVisible(appID: "shop", elementID: "target")
    )
    try irreversibleRequire(!visible.condition.isStateLevel, "A visibility assertion was treated as state-level")
    let app = GoalExpectation(description: "MODEL-EXPECTATION-DESCRIPTION", condition: .foregroundAppIs("shop"))
    try irreversibleRequire(!app.condition.isStateLevel, "A foreground assertion was treated as state-level")
}

func verifyDepthSnapshotDiffCoversL3() throws {
    // R3 收口：L3 效果层＝操作后观察出现匹配签名，且基线快照中不存在（diff）。
    let verifier = StructuredObservationVerifier()
    let gained = GoalExpectation(
        description: "MODEL-EXPECTATION-DESCRIPTION",
        condition: .elementSignatureGained(appID: "shop", signature: "订单已创建")
    )
    try irreversibleRequire(gained.verificationLevel == "L3", "An effect condition was not graded L3")
    try irreversibleRequire(gained.condition.isStateLevel, "An L3 diff condition did not satisfy the irreversible gate")

    let before = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 1, source: .accessibilityTree,
        elements: [ObservedElement(identifier: "cart", label: "购物车", value: "2 件")]
    )
    let after = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 2, source: .accessibilityTree,
        elements: [
            ObservedElement(identifier: "cart", label: "购物车", value: "3 件"),
            ObservedElement(identifier: "banner", label: "订单已创建 · 3 件商品", visibility: .visible)
        ]
    )
    let baseline = StructuredObservationVerifier.signatureSet(of: before)
    try irreversibleRequire(
        verifier.verify(gained, against: .available(after), baselineSignatureSet: baseline) == .achieved,
        "A genuinely gained element was not verified"
    )

    // The signature already existed before the action: the diff proves nothing.
    // The baseline itself must contain the needle for the diff to reject it.
    let staleBaseline = StructuredObservationVerifier.signatureSet(of: DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 1, source: .accessibilityTree,
        elements: [
            ObservedElement(identifier: "cart", label: "购物车", value: "2 件"),
            ObservedElement(identifier: "banner", label: "订单已创建 · 2 件商品", visibility: .visible)
        ]
    ))
    let preExisting = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 2, source: .accessibilityTree,
        elements: [ObservedElement(identifier: "banner", label: "订单已创建 · 3 件商品", visibility: .visible)]
    )
    if case let .notAchieved(reason) = verifier.verify(gained, against: .available(preExisting), baselineSignatureSet: staleBaseline) {
        try irreversibleRequire(reason.contains("already existed before the action"), "A baseline hit was rejected with the wrong copy")
    } else {
        try irreversibleRequire(false, "A pre-existing element passed the gained diff")
    }

    // No matching element at all: plain notAchieved.
    let empty = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 2, source: .accessibilityTree, elements: []
    )
    if case .notAchieved = verifier.verify(gained, against: .available(empty), baselineSignatureSet: baseline) {
        // expected
    } else {
        try irreversibleRequire(false, "A missing element was not reported notAchieved")
    }

    // App mismatch stays notAchieved.
    let otherApp = DeviceObservation(
        deviceID: "phone", foregroundAppID: "other", revision: 2, source: .accessibilityTree,
        elements: [ObservedElement(identifier: "banner", label: "订单已创建", visibility: .visible)]
    )
    if case .notAchieved = verifier.verify(gained, against: .available(otherApp), baselineSignatureSet: baseline) {
        // expected
    } else {
        try irreversibleRequire(false, "An app mismatch passed the gained diff")
    }

    // Missing baseline can never claim success: it stays unconfirmed with the
    // fixed guidance copy, on both the diff API and the plain protocol path.
    if case let .unconfirmed(reason) = verifier.verify(gained, against: .available(after), baselineSignatureSet: nil) {
        try irreversibleRequire(reason.contains("缺少操作前基线快照"), "A missing baseline used the wrong copy")
    } else {
        try irreversibleRequire(false, "A missing baseline was not unconfirmed")
    }
    if case .unconfirmed = verifier.verify(gained, against: .available(after)) {
        // expected: the baseline-free protocol path never achieves an L3 diff
    } else {
        try irreversibleRequire(false, "The baseline-free path did not stay unconfirmed for L3")
    }

    // signatureSet normalization: labels and values, lowercased, trimmed,
    // empties dropped.
    let noisy = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 1, source: .accessibilityTree,
        elements: [
            ObservedElement(identifier: "a", label: "  Ready To Ship ", value: nil),
            ObservedElement(identifier: "b", label: nil, value: ""),
            ObservedElement(identifier: "c", label: nil, value: "In Stock")
        ]
    )
    let signatures = StructuredObservationVerifier.signatureSet(of: noisy)
    try irreversibleRequire(signatures == ["ready to ship", "in stock"], "signatureSet normalization drifted: \(signatures)")
}
