import Foundation
import XueCore

// StallDetector: local loop detection with presence-driven escalation.

private struct StallCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func stallRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw StallCheckFailure(description: message) }
}

private func stallLabels(_ labels: String...) -> [String] { labels }

private func stallRecordObservation(
    _ detector: inout StallDetector,
    app: String = "shop",
    labels: [String],
    screenshot: Data? = nil
) -> StallDetector.Event? {
    detector.recordObservation(app: app, labels: labels, screenshot: screenshot)
}

private func stallRecordStep(
    _ detector: inout StallDetector,
    app: String = "shop",
    labels: [String],
    screenshot: Data? = nil,
    actionFingerprint: String? = nil
) -> StallDetector.Event? {
    detector.recordStep(app: app, labels: labels, screenshot: screenshot, actionFingerprint: actionFingerprint)
}

func stallDetectorSignalsEscalateByPresence() throws {
    // A pure re-observation stream walks the whole ladder: hint (L1) →
    // explore (L2) → rescue (L3), then a response window, then saturation.
    var detector = StallDetector()
    try stallRequire(stallRecordObservation(&detector, labels: stallLabels("Target")) == nil, "First observation escalated")
    try stallRequire(stallRecordObservation(&detector, labels: stallLabels("Target")) == nil, "Second observation escalated early")
    guard case .escalate(level: 1)? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "Third identical observation did not raise rung 1")
    }
    guard case .escalate(level: 2)? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "Continued stuck evidence did not raise rung 2")
    }
    guard case .escalate(level: 3)? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "Continued stuck evidence did not raise rung 3")
    }
    try stallRequire(stallRecordObservation(&detector, labels: stallLabels("Target")) == nil,
                     "The first post-rescue record saturated inside the grace window")
    try stallRequire(stallRecordObservation(&detector, labels: stallLabels("Target")) == nil,
                     "The second post-rescue record saturated inside the grace window")
    guard case .saturated? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "Stuck evidence past the grace window did not saturate")
    }
}

func stallDetectorEvidenceBreakResetsLevel() throws {
    // A changed screen is "the model changed approach": the level clears and
    // a fresh stuck streak starts back at rung 1.
    var detector = StallDetector()
    _ = stallRecordObservation(&detector, labels: stallLabels("Target"))
    _ = stallRecordObservation(&detector, labels: stallLabels("Target"))
    guard case .escalate(level: 1)? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "Fixture did not reach rung 1")
    }
    try stallRequire(stallRecordObservation(&detector, labels: stallLabels("Different")) == nil, "A changed screen still escalated")
    try stallRequire(detector.currentLevel == 0, "Level did not clear when the screen changed")
    _ = stallRecordObservation(&detector, labels: stallLabels("Different"))
    guard case .escalate(level: 1)? = stallRecordObservation(&detector, labels: stallLabels("Different")) else {
        throw StallCheckFailure(description: "A fresh stuck streak did not restart at rung 1")
    }
}

func stallDetectorSignalsStayInTheirLanes() throws {
    // Signal B alone (screen always changing, same action target) must fire;
    // signal C alone (screenshots repeating inside one app) must fire; an app
    // switch resets the screenshot signal even with identical screenshot data.
    // Signal B alone: the SAME target re-tapped on an unchanged screen.
    // (The same target across CHANGING screens is legal pagination and is
    // covered by the legal-batch check below.)
    var actionOnly = StallDetector()
    for _ in 0..<3 {
        _ = stallRecordStep(&actionOnly, labels: stallLabels("Same-Screen"), actionFingerprint: "same-target")
    }
    guard case .escalate(level: 1)? = stallRecordStep(&actionOnly, labels: stallLabels("Same-Screen"), actionFingerprint: "same-target") else {
        throw StallCheckFailure(description: "Repeated identical actions on an unchanged screen did not escalate")
    }
    // Pagination: the same target across changing screens must NOT escalate.
    var pagination = StallDetector()
    for index in 0..<6 {
        let event = stallRecordStep(&pagination, labels: stallLabels("Page-\(index)"), actionFingerprint: "next-page")
        try stallRequire(event == nil, "Legal pagination escalated at page \(index)")
    }
    try stallRequire(pagination.currentLevel == 0, "Pagination left a stuck level behind")

    var screenshotOnly = StallDetector()
    let shot = Data("IDENTICAL-BYTES".utf8)
    for index in 0..<2 {
        _ = stallRecordStep(&screenshotOnly, app: "reader", labels: stallLabels("Moves-\(index)"), screenshot: shot)
    }
    guard case .escalate(level: 1)? = stallRecordStep(&screenshotOnly, app: "reader", labels: stallLabels("Moves-2"), screenshot: shot) else {
        throw StallCheckFailure(description: "Repeating screenshots did not escalate on their own")
    }
    _ = stallRecordStep(&screenshotOnly, app: "other", labels: stallLabels("Moves-3"), screenshot: shot)
    try stallRequire(stallRecordStep(&screenshotOnly, app: "other", labels: stallLabels("Moves-4"), screenshot: shot) == nil, "An app switch did not reset the screenshot signal")
}

func stallDetectorDeliveredActionResetsScreenStreak() throws {
    // Signal A does not accumulate across a delivered action: acting is
    // progress even when the screen has not changed yet.
    var detector = StallDetector()
    _ = stallRecordObservation(&detector, labels: stallLabels("Target"))
    _ = stallRecordObservation(&detector, labels: stallLabels("Target"))
    _ = stallRecordStep(&detector, labels: stallLabels("Target"), actionFingerprint: "fresh-target")
    try stallRequire(detector.currentLevel == 0, "A delivered action did not clear the screen streak")
    _ = stallRecordObservation(&detector, labels: stallLabels("Target"))
    guard case .escalate(level: 1)? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "The screen streak did not restart after the delivered action")
    }
}

func stallDetectorLegalSameScreenBatchNeverEscalates() throws {
    // The flagship false-positive guard: eight delivered steps over one
    // unchanged screen with distinct targets (a legal same-screen batch) must
    // never escalate when screenshots are unavailable.
    var detector = StallDetector()
    for index in 0..<8 {
        let event = stallRecordStep(&detector, labels: stallLabels("Target"), actionFingerprint: "row-\(index)")
        try stallRequire(event == nil, "Legal same-screen step \(index) escalated: \(String(describing: event))")
    }
    try stallRequire(detector.currentLevel == 0, "A legal same-screen batch left a stuck level behind")
}

func stallDetectorResetClearsEverything() throws {
    var detector = StallDetector()
    for _ in 0..<8 {
        _ = stallRecordObservation(&detector, labels: stallLabels("Target"))
    }
    guard case .saturated? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "Fixture did not saturate")
    }
    detector.reset()
    try stallRequire(detector.currentLevel == 0, "Reset kept the level")
    for _ in 0..<2 {
        try stallRequire(stallRecordObservation(&detector, labels: stallLabels("Target")) == nil, "Reset kept the streaks")
    }
    guard case .escalate(level: 1)? = stallRecordObservation(&detector, labels: stallLabels("Target")) else {
        throw StallCheckFailure(description: "After reset the ladder did not start fresh")
    }
}
