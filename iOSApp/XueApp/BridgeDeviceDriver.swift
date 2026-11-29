import Foundation
import UIKit
import Vision
import XueCore

private final class PendingBridgeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Serializes the in-process automation session. Every action still goes
/// through the coordinator's approval, context and delivery checks.
final class BridgeDeviceDriver: DeviceDriver, @unchecked Sendable {
    let capabilities: Set<DeviceCapability> = [.accessibilityRead, .screenshot, .tap, .openApp, .scroll, .swipe]

    private let session = XueBridgeDeviceSession()
    private let queue = DispatchQueue(label: "app.xue.mobile.bridge.driver")
    private let screen: CGRect
    private let deviceID: String
    private var revisionCounter: UInt64 = 0
    private var latest: DeviceObservation?
    private var tapTargets: [String: CGPoint] = [:]
    private var visitedExternalApp = false
    private var lastForegroundPID: Int32 = 0
    private var appBundleIDsByPID: [Int32: String] = [:]
    private var idleDisconnect: DispatchWorkItem?
    private var connectionGeneration: UInt64 = 0

    var awaitingSystemAuthorization: Bool {
        get async { session.isAwaitingSystemAuthorization }
    }

    private enum PreparationPending: Error { case systemActivation }
    /// Mirrors the user's screenshot setting. When off, observations carry no
    /// pixels at all; when on, the downstream payload still suppresses the
    /// image for sensitive screens and unauthorized redaction states.
    var screenshotEnabled = false

    @MainActor
    init() {
        screen = UIScreen.main.bounds
        deviceID = UIDevice.current.identifierForVendor?.uuidString ?? "local-device"
    }

    func currentContext() async throws -> DeviceContext {
        try await onQueue { [self] in
            guard let approved = latest else { throw DeviceError.staleObservation }
            let current = try capture(revision: approved.revision)
            // A preflight read validates the published revision without
            // publishing a new one. Whole-tree equality would reject harmless
            // animation jitter; the action's target is revalidated in
            // perform() against the live screen instead.
            guard current.deviceID == approved.deviceID,
                  current.foregroundAppID == approved.foregroundAppID else {
                latest = nil
                tapTargets = [:]
                throw DeviceError.staleObservation
            }
            return DeviceContext(
                deviceID: current.deviceID,
                foregroundAppID: current.foregroundAppID,
                observationRevision: current.revision,
                focusedElementID: current.elements.first(where: { $0.focusState == .focused })?.identifier
            )
        }
    }

    func observe() async -> ObservationResult {
        do {
            while true {
                try Task.checkCancellation()
                do {
                    let observation = try await onQueue { [self] in
                        revisionCounter &+= 1
                        let observation = try capture(revision: revisionCounter)
                        latest = observation
                        tapTargets = Dictionary(uniqueKeysWithValues: observation.elements.compactMap { element in
                            guard let frame = element.frame else { return nil }
                            let rect = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
                            let center = CGPoint(x: rect.midX, y: rect.midY)
                            guard screen.contains(center) else { return nil }
                            return (element.identifier, center)
                        })
                        return observation
                    }
                    try Task.checkCancellation()
                    return .available(observation)
                } catch is PreparationPending {
                    // Poll the same native activation. Waiting never submits a
                    // second enable and remains cancellable between polls.
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        } catch is CancellationError {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    session.cancelPendingStart()
                    latest = nil
                    tapTargets = [:]
                    continuation.resume()
                }
            }
            return .unavailable(.cancelled)
        } catch let error as DeviceError {
            switch error {
            case let .unavailable(detail):
                return .unavailable(.failed(source: .accessibilityTree, reason: detail))
            default:
                return .unavailable(.failed(source: .accessibilityTree, reason: "observe failed"))
            }
        } catch {
            return .unavailable(.failed(source: .accessibilityTree, reason: "observe failed"))
        }
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        try await onQueue { [self] in
            guard let approved = latest,
                  approved.deviceID == observation.deviceID,
                  approved.revision == observation.revision else { throw DeviceError.staleObservation }
            switch action.kind {
            case .tap(let elementID):
                // Element trees jitter while pages settle; the tap target is
                // revalidated against the live screen, not the approved copy.
                let fresh = try capture(revision: observation.revision)
                guard fresh.foregroundAppID == observation.foregroundAppID else {
                    latest = nil
                    tapTargets = [:]
                    throw DeviceError.staleObservation
                }
                guard let element = fresh.elements.first(where: { $0.identifier == elementID }),
                      let frame = element.frame,
                      element.visibility != .notVisible else { throw DeviceError.staleObservation }
                if let approvedElement = approved.elements.first(where: { $0.identifier == elementID }),
                   let approvedFrame = approvedElement.frame {
                    guard abs(approvedFrame.x - frame.x) <= 2, abs(approvedFrame.y - frame.y) <= 2,
                          abs(approvedFrame.width - frame.width) <= 2, abs(approvedFrame.height - frame.height) <= 2 else {
                        throw DeviceError.staleObservation
                    }
                }
                let point = CGPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
                guard screen.contains(point) else { throw DeviceError.invalidAction("tap target outside screen") }
                return deliver { try session.tap(at: point) }
            case .tapCoordinate(let x, let y):
                let point = CGPoint(x: x, y: y)
                guard point.x.isFinite, point.y.isFinite, screen.contains(point) else {
                    throw DeviceError.invalidAction("tap point outside screen")
                }
                // A coordinate approved against an earlier screen may land on
                // a sensitive field after an animation; revalidate before the
                // touch and force a fresh, re-authorized observation otherwise.
                let fresh = try capture(revision: observation.revision)
                guard fresh.foregroundAppID == observation.foregroundAppID else {
                    latest = nil
                    tapTargets = [:]
                    throw DeviceError.staleObservation
                }
                let landsOnSensitive = fresh.elements.contains { element in
                    guard element.isSensitive, let frame = element.frame else { return false }
                    return point.x >= frame.x && point.x < frame.x + frame.width
                        && point.y >= frame.y && point.y < frame.y + frame.height
                }
                guard !landsOnSensitive else { throw DeviceError.staleObservation }
                return deliver { try session.tap(at: point) }
            case .openApp(let bundleID):
                let receipt = deliver { try session.launchApp(withBundleID: bundleID) }
                if receipt.delivery == .sent {
                    if bundleID != Bundle.main.bundleIdentifier { visitedExternalApp = true }
                    // Launch acknowledgement can precede the foreground switch.
                    // Wait for read evidence before the tool's post-action read;
                    // never repeat the launch request if it is slow.
                    let deadline = Date().addingTimeInterval(2)
                    while Date() < deadline {
                        if let current = try? capture(revision: observation.revision),
                           current.foregroundAppID != observation.foregroundAppID {
                            if current.foregroundAppID == bundleID || current.foregroundAppID.hasPrefix("pid-") {
                                appBundleIDsByPID[lastForegroundPID] = bundleID
                                break
                            }
                        }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                }
                return receipt
            case .scroll(let direction, let amount):
                guard amount > 0, amount <= 1 else { throw DeviceError.invalidAction("scroll amount outside range") }
                let center = CGPoint(x: screen.midX, y: screen.midY)
                var delta = CGVector.zero
                switch direction {
                case .down: delta.dy = -screen.height * 0.5 * amount
                case .up: delta.dy = screen.height * 0.5 * amount
                case .right: delta.dx = -screen.width * 0.5 * amount
                case .left: delta.dx = screen.width * 0.5 * amount
                }
                let start = CGPoint(x: center.x - delta.dx / 2, y: center.y - delta.dy / 2)
                let end = CGPoint(x: center.x + delta.dx / 2, y: center.y + delta.dy / 2)
                return deliver { try session.drag(from: start, to: end) }
            case .swipe(let from, let to):
                let start = CGPoint(x: from.x + from.width / 2, y: from.y + from.height / 2)
                let end = CGPoint(x: to.x + to.width / 2, y: to.y + to.height / 2)
                guard screen.contains(start), screen.contains(end) else { throw DeviceError.invalidAction("swipe outside screen") }
                return deliver { try session.drag(from: start, to: end) }
            default:
                throw DeviceError.unsupported(action.requiredCapability)
            }
        }
    }

    func stop() async {
        await disconnect()
    }

    /// Explicit teardown, also used before handing control to a UI runner.
    func disconnect() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                cancelIdleDisconnect()
                session.stop()
                clearRunContext()
                continuation.resume()
            }
        }
    }

    private func clearRunContext() {
        latest = nil
        tapTargets = [:]
        appBundleIDsByPID = [:]
        lastForegroundPID = 0
    }

    private func cancelIdleDisconnect() {
        connectionGeneration &+= 1
        idleDisconnect?.cancel()
        idleDisconnect = nil
    }

    private func scheduleIdleDisconnect() {
        cancelIdleDisconnect()
        let generation = connectionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            self.session.stop()
            self.idleDisconnect = nil
        }
        idleDisconnect = work
        queue.asyncAfter(deadline: .now() + 120, execute: work)
    }

    func presentApprovalConversation() async -> Bool {
        if await MainActor.run(body: { UIApplication.shared.applicationState == .active }) { return true }
        do {
            try await onQueue { [self] in
                try session.launchApp(withBundleID: Bundle.main.bundleIdentifier ?? "app.xue.mobile")
            }
            for _ in 0..<30 {
                try Task.checkCancellation()
                if await MainActor.run(body: { UIApplication.shared.applicationState == .active }) { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {}
        return false
    }

    /// Approval is bound to the original process. Relaunching a different
    /// process or failing to restore it never authorizes a device input.
    func restoreAfterApproval(to appID: String) async -> Bool {
        do {
            return try await onQueue { [self] in
                guard latest?.foregroundAppID == appID else { return false }
                let pid = appID.hasPrefix("pid-") ? Int32(appID.dropFirst(4)) : lastForegroundPID
                guard let pid, pid > 0 else { return false }
                if session.foregroundProcessID() == pid { return true }
                guard let bundleID = appBundleIDsByPID[pid] else { return false }
                try session.launchApp(withBundleID: bundleID)
                let deadline = Date().addingTimeInterval(3)
                while Date() < deadline {
                    if session.foregroundProcessID() == pid { return true }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                return false
            }
        } catch { return false }
    }

    /// Host navigation after the input loop has finished; never a model tool.
    /// Cleanup must also run when the model task was cancelled.
    func finishRun(reuseConnection: Bool = true) async -> Bool {
        let shouldReturn = await MainActor.run { UIApplication.shared.applicationState != .active }
        let result: (launched: Bool, shouldWait: Bool) = await withCheckedContinuation { continuation in
            queue.async { [self] in
                var success = true
                let returnNeeded = visitedExternalApp && shouldReturn
                if returnNeeded {
                    do {
                        try session.launchApp(withBundleID: Bundle.main.bundleIdentifier ?? "app.xue.mobile")
                    } catch {
                        success = false
                    }
                }
                visitedExternalApp = false
                clearRunContext()
                if reuseConnection && session.isRunning {
                    scheduleIdleDisconnect()
                    DiagnosticsLog.log("session: retained for next device task (idle limit 120s)")
                } else {
                    cancelIdleDisconnect()
                    session.stop()
                }
                continuation.resume(returning: (success, returnNeeded))
            }
        }
        guard result.launched else { return false }
        if result.shouldWait {
            for _ in 0..<30 {
                if await MainActor.run(body: { UIApplication.shared.applicationState == .active }) { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return false
        }
        return true
    }

    // MARK: - Session queue

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let cancellation = PendingBridgeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result(catching: work))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func capture(revision: UInt64) throws -> DeviceObservation {
        cancelIdleDisconnect()
        do { try session.start() } catch {
            let native = error as NSError
            if native.domain == "XueBridge", native.code == 14 {
                throw PreparationPending.systemActivation
            }
            // Fixed stage codes only (domain + number); raw system text is
            // never forwarded. This is what turns "读不了屏" into a diagnosable
            // failure like "automationSession XueBridge/4".
            let failure = error as NSError
            let code = failure.domain == "XueBridge" ? failure.code : -1
            throw DeviceError.unavailable("automationSession XueBridge/\(code)")
        }
        var foregroundPID: Int32 = 0
        var error: NSError?
        let entries = session.observeForegroundPID(&foregroundPID, error: &error)
        guard error == nil, !entries.isEmpty, foregroundPID > 0 else {
            let code = (error as NSError?)?.code ?? -1
            throw DeviceError.unavailable("observe XueBridge/\(code)")
        }
        lastForegroundPID = foregroundPID
        if let bundleID = entries.first?["appBundleID"] as? String { appBundleIDsByPID[foregroundPID] = bundleID }
        if foregroundPID != ProcessInfo.processInfo.processIdentifier { visitedExternalApp = true }
        var elements: [ObservedElement] = []
        var identifiers = Set<String>()
        for (index, entry) in entries.enumerated() {
            let frame = (entry["frame"] as? NSValue)?.cgRectValue
            let base = (entry["identifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "e\(index)"
            var identifier = base
            while !identifiers.insert(identifier).inserted { identifier += "#\(index)" }
            let label = entry["label"] as? String
            let value = entry["value"] as? String
            let secure = (entry["type"] as? Int) == 50 // XCUIElementTypeSecureTextField (XCUIElementTypes.h)
            // A frame intersecting the screen IS visible evidence: the verifier
            // judges an element there achieved (P0-2 fix — the old mapping
            // reported .unknown and made elementIsVisible verification a dead
            // path for the whole AX tree).
            let visible = ElementVisibility.fromFrame(
                hasFrame: frame != nil,
                intersectsScreen: frame.map { screen.intersects($0) } ?? false)
            elements.append(ObservedElement(
                identifier: identifier,
                label: label,
                value: value,
                frame: frame.map { ElementFrame(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) },
                visibility: visible,
                focusState: (entry["hasKeyboardFocus"] as? Bool) == true ? .focused : .unknown,
                isSensitive: secure || Self.looksSensitive(label: label, value: value)
            ))
        }
        var source: ObservationSource = .accessibilityTree
        let readableCount = elements.filter { !($0.label ?? $0.value ?? "").isEmpty }.count
        let axCount = elements.count
        // One capture serves both OCR and the model-visible image. Sensitive
        // screens are never captured: OCR must not read around secrets, and
        // the payload gate would suppress the image anyway.
        let sensitiveElements = elements.contains(where: \.isSensitive)
        var screenData: Data?
        var ocrCount = 0
        if !sensitiveElements {
            screenData = screenshotEnabled ? try? session.captureScreen() : nil
            let unreadable = readableCount < 6 || (elements.count >= 30 && readableCount * 3 < elements.count)
            if unreadable {
                if screenData == nil { screenData = try? session.captureScreen() }
                let recognized = recognizeScreenText(with: screenData)
                if !recognized.isEmpty {
                    elements += recognized
                    ocrCount = recognized.count
                    source = .textRecognition
                }
            }
        }
        // Fixed counts only — this split is what separates "the AX tree came
        // back unlabeled" from "OCR found no text on the rendered screen"
        // when a real-device run reads almost nothing (Safari 2026-11-17).
        DiagnosticsLog.log("observation merge: ax=\(axCount) axReadable=\(readableCount) ocr=\(ocrCount) screen=\(screenData != nil)")
        return DeviceObservation(
            deviceID: deviceID,
            foregroundAppID: (entries.first?["appBundleID"] as? String) ?? "pid-\(foregroundPID)",
            revision: revision,
            source: source,
            elements: elements,
            screenshotData: screenData
        )
    }

    private func recognizeScreenText(with data: Data?) -> [ObservedElement] {
        guard let data, !data.isEmpty else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        do { try VNImageRequestHandler(data: data).perform([request]) } catch { return [] }
        let candidates: [ObservedElement] = (request.results ?? []).prefix(150).enumerated().compactMap { index, result in
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.5, !candidate.string.isEmpty else { return nil }
            let box = result.boundingBox
            let text = candidate.string
            return ObservedElement(
                identifier: "ocr-\(index)", label: text, value: text,
                frame: ElementFrame(x: box.minX * screen.width, y: (1 - box.maxY) * screen.height, width: box.width * screen.width, height: box.height * screen.height),
                visibility: .visible,
                isSensitive: Self.looksSensitive(label: text, value: nil)
                    || (text.allSatisfy(\.isNumber) && (4...8).contains(text.count))
            )
        }
        // OCR has no secure-field hierarchy. If it detects a secret-related
        // label, discard this recognition pass instead of exporting adjacent
        // values as unrelated text. The image itself never leaves this method.
        guard !candidates.contains(where: { Self.looksSensitive(label: $0.label, value: nil) }) else { return [] }
        return candidates
    }

    private func deliver(_ input: () throws -> Void) -> ActionReceipt {
        do {
            try input()
            return ActionReceipt(delivery: .sent)
        } catch {
            let error = error as NSError
            // The bridge distinguishes a refusal from a reply timeout. An
            // unrecognized error after dispatch also leaves delivery unknown.
            let detail = error.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
            if detail.contains("refused") || (error.domain == "XueBridge" && [20, 21, 22, 30, 31].contains(error.code)) {
                return ActionReceipt(delivery: .notSent)
            }
            return ActionReceipt(delivery: .unknown)
        }
    }

    private static func looksSensitive(label: String?, value: String?) -> Bool {
        let text = ((label ?? "") + " " + (value ?? "")).lowercased()
        return ["password", "passcode", "密码", "验证码", "otp", "secret"].contains { text.contains($0) }
    }
}
