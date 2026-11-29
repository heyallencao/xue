import Foundation

/// Local loop/stall detection for device task runs. Pure judgment, no I/O and
/// no model involvement: escalation is driven by the *continued presence* of
/// stuck evidence, not by counting to a threshold exactly once.
///
/// Signals (any one is sufficient):
/// - A: the screen signature (foreground app + element labels + count) has
///   stayed identical for `signatureThreshold` consecutive *action-less*
///   observations. A delivered action resets the streak: acting is progress
///   even when the screen has not changed yet (legal multi-step batches tap
///   several targets on one screen), so "screen unchanged" alone is not
///   spinning — "re-observing without ever acting" is.
/// - B: the same action target fingerprint has been delivered
///   `actionThreshold` times in a row *on an unchanged screen* (same target,
///   page never reacts). Tapping the same target across changing screens is
///   legal pagination and resets the streak.
/// - C: screenshot digests have stayed similar (same foreground app) for
///   `screenshotThreshold` consecutive post-action reads. With screenshots
///   disabled this signal is unavailable; B plus the action budget remain
///   the backstop for "tapping everywhere on a dead screen".
///
/// Every record call escalates at most one rung: 1 → hint, 2 → explore,
/// 3 → rescue. A record call while evidence keeps arriving at rung 3 reports
/// `saturated` (the caller stops the run). Evidence breaking — the screen or
/// targets actually changed, i.e. the model changed approach — clears the
/// level, which is the "user answered / takeover happened" reset.
public struct StallDetector: Sendable {
    public enum Event: Sendable, Equatable {
        /// The detector climbed one rung (1...3).
        case escalate(level: Int)
        /// Evidence kept arriving while already at rung 3: the run is wedged.
        case saturated
    }

    public static let signatureThreshold = 3
    public static let actionThreshold = 4
    public static let screenshotThreshold = 3
    /// After rung 3 (rescue) the model and user deserve a response window:
    /// only saturate after this many further stuck records.
    public static let rescueGraceSteps = 2

    private var lastApp: String?
    private var lastSignature: String?
    private var signatureRun = 0
    private var lastActionFingerprint: String?
    private var actionRun = 0
    private var lastScreenshotHash: UInt64?
    private var screenshotRun = 0
    private var level = 0
    private var rescueGrace = 0

    public init() {}

    public var currentLevel: Int { level }


    /// Records one delivered action together with the post-action screen.
    /// Returns the escalation event when stuck evidence is present. A
    /// delivered action resets signal A: acting is progress.
    public mutating func recordStep(
        app: String,
        labels: [String],
        screenshot: Data?,
        actionFingerprint: String?
    ) -> Event? {
        let unchanged = recordObservationState(app: app, labels: labels, screenshot: screenshot, deliveredAction: true)
        if let actionFingerprint {
            // B requires the screen to be stuck too: re-tapping one target
            // across changing screens is pagination, not spinning.
            if actionFingerprint == lastActionFingerprint, unchanged {
                actionRun += 1
            } else {
                actionRun = 1
                lastActionFingerprint = actionFingerprint
            }
        }
        return escalateIfStuck()
    }

    /// Records a read-only observation (no action delivered): signal A
    /// accumulates here.
    public mutating func recordObservation(app: String, labels: [String], screenshot: Data?) -> Event? {
        _ = recordObservationState(app: app, labels: labels, screenshot: screenshot, deliveredAction: false)
        return escalateIfStuck()
    }

    /// Full reset for a new run.
    public mutating func reset() { self = StallDetector() }

    /// Returns whether the signature matched the previous record's.
    private mutating func recordObservationState(app: String, labels: [String], screenshot: Data?, deliveredAction: Bool) -> Bool {
        let signature = app + "|" + labels.sorted().joined(separator: ",") + "|" + String(labels.count)
        let unchanged = signature == lastSignature
        if unchanged && !deliveredAction {
            // Only action-less re-observations accumulate the streak.
            signatureRun += 1
        } else {
            signatureRun = 1
        }
        lastSignature = signature
        // The screenshot signal is only meaningful inside one foreground app;
        // an app switch is progress by definition.
        if app != lastApp {
            lastApp = app
            lastScreenshotHash = nil
            screenshotRun = 0
        }
        guard let screenshot, !screenshot.isEmpty else {
            lastScreenshotHash = nil
            screenshotRun = 0
            return unchanged
        }
        let hash = Self.approximateScreenshotHash(screenshot)
        if let lastScreenshotHash, Self.similar(lastScreenshotHash, hash) {
            screenshotRun += 1
        } else {
            screenshotRun = 1
            lastScreenshotHash = hash
        }
        return unchanged
    }

    private mutating func escalateIfStuck() -> Event? {
        let stuck = signatureRun >= Self.signatureThreshold
            || actionRun >= Self.actionThreshold
            || screenshotRun >= Self.screenshotThreshold
        guard stuck else {
            level = 0
            rescueGrace = 0
            return nil
        }
        guard level < 3 else {
            // Rung 3 already fired: the rescue message owns a response window.
            // Saturation waits until the grace steps of continued stuck
            // evidence are spent.
            if rescueGrace > 0 {
                rescueGrace -= 1
                return nil
            }
            return .saturated
        }
        level += 1
        if level == 3 { rescueGrace = Self.rescueGraceSteps }
        return .escalate(level: level)
    }

    /// Pure-data digest of screenshot bytes: XOR-fold of sampled bytes through
    /// an FNV-style mixer. Identical data always yields an identical digest;
    /// similarity is a tiny Hamming distance. Real perceptual similarity under
    /// compression noise is a device-calibration concern; signals A/B carry
    /// the main load on-device.
    static func approximateScreenshotHash(_ data: Data) -> UInt64 {
        var hash = UInt64(0xcbf29ce484222325)
        let stride = max(1, data.count / 512)
        var offset = 0
        while offset < data.count {
            hash = (hash ^ UInt64(data[data.startIndex + offset])) &* 0x100000001b3
            offset += stride
        }
        return hash
    }

    static func similar(_ lhs: UInt64, _ rhs: UInt64) -> Bool {
        lhs == rhs || (lhs ^ rhs).nonzeroBitCount <= 2
    }
}
