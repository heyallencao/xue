import AVKit
import Observation
import SwiftUI
import UIKit
import XueCore

struct FloatingConversationContent: Equatable {
    var phase = "等待开始"
    var question = ""
    var reply = "发送目标后，在这里查看对话与执行进度。"
}

/// PiP carries a locally rendered conversation, not a capture of the device.
@MainActor
@Observable
final class ConversationFloatingWindow: NSObject {
    private(set) var isActive = false
    private(set) var isStarting = false
    private(set) var notice: String?
    let isSupported = AVPictureInPictureController.isPictureInPictureSupported()
    @ObservationIgnored let displayLayer = AVSampleBufferDisplayLayer()
    @ObservationIgnored var content: (() -> FloatingConversationContent)?
    @ObservationIgnored var onStopRequested: (() -> Void)?
    @ObservationIgnored var onStarted: (() -> Void)?
    @ObservationIgnored var onClosed: (() -> Void)?
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var possibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var startTimeout: Task<Void, Never>?
    @ObservationIgnored private var machine = FloatingWindowMachine()
    @ObservationIgnored private var paused = false
    @ObservationIgnored private var cachedContent: FloatingConversationContent?
    @ObservationIgnored private var cachedImage: CGImage?

    /// The checked machine decides; this wrapper mirrors its published state
    /// back into the observed properties so SwiftUI keeps re-rendering.
    @discardableResult
    private func send(_ event: FloatingWindowMachine.Event) -> [FloatingWindowMachine.Decision] {
        let decisions = machine.send(event)
        isActive = machine.isActive
        isStarting = machine.isStarting
        return decisions
    }

    private func perform(_ decisions: [FloatingWindowMachine.Decision]) {
        for decision in decisions {
            switch decision {
            case .issueStart: controller?.startPictureInPicture()
            case .stopPictureInPicture: controller?.stopPictureInPicture()
            case .releasePlayback: releasePlayback()
            case .requestTaskStop: onStopRequested?()
            }
        }
    }

    private func handle(_ event: FloatingWindowMachine.Event) {
        perform(send(event))
    }

    func attach() {
        guard controller == nil, isSupported else { return }
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                       sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
        displayLayer.videoGravity = .resizeAspect
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.requiresLinearPlayback = true
        // Explicit start follows the user's send/toggle gesture.
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.startIfPossible() }
        }
        renderFrame()
        startIfPossible()
    }

    func start() {
        guard !isActive, !isStarting else { return }
        guard isSupported else { notice = "这台设备不支持对话浮窗。"; return }
        notice = nil
        paused = false
        handle(.startRequested)
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try audio.setActive(true)
        } catch {
            failStart()
            return
        }
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
                let began = type == AVAudioSession.InterruptionType.began.rawValue
                let ended = type == AVAudioSession.InterruptionType.ended.rawValue
                // queue: .main guarantees the main thread; handle the event
                // SYNCHRONOUSLY on this runloop pass. A Task hop would let a
                // synchronous AVKit setPlaying(false) (incoming call) run
                // before the interruption flag is set and terminate the task.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if began {
                        self.handle(.systemInterruptionBegan)
                    } else if ended {
                        self.handle(.systemInterruptionEnded)
                    }
                }
            }
        }
        if timer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.renderFrame() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        renderFrame()
        startIfPossible()
        startTimeout?.cancel()
        startTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.isStarting else { return }
            self.failStart()
        }
    }

    func stop() {
        // The machine revokes a start that was issued but never became
        // active, so a late DidStart cannot freeze a torn-down window.
        handle(.userStopRequested)
    }

    private func startIfPossible() {
        guard machine.isStarting, !machine.startIssued, controller?.isPictureInPicturePossible == true else { return }
        handle(.startPossible)
    }

    private func failStart() {
        notice = "对话浮窗未能开启；可在执行设置中重试。"
        handle(.startFailed)
    }

    private func releasePlayback() {
        timer?.invalidate()
        timer = nil
        startTimeout?.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func renderFrame() {
        let snapshot = content?() ?? FloatingConversationContent()
        if cachedContent != snapshot || cachedImage == nil {
            cachedContent = snapshot
            cachedImage = Self.draw(snapshot)
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData, let image = cachedImage else { return }
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, 640, 400, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(pixelBuffer), width: 640, height: 400,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) {
            context.draw(image, in: CGRect(x: 0, y: 0, width: 640, height: 400))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                           formatDescriptionOut: &format) == noErr, let format else { return }
        let time = displayLayer.controlTimebase.map { CMTimebaseGetTime($0) } ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 2),
                                       presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        if CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample {
            renderer.enqueue(sample)
            startIfPossible()
        }
    }

    private static func draw(_ content: FloatingConversationContent) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: 640, height: 400), format: format).image { context in
            UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
            func text(_ value: String, rect: CGRect, size: CGFloat, color: UIColor, weight: UIFont.Weight = .regular) {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byTruncatingTail
                paragraph.lineSpacing = 6
                (value as NSString).draw(in: rect, withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight),
                    .foregroundColor: color, .paragraphStyle: paragraph])
            }
            text("雪糕", rect: CGRect(x: 28, y: 22, width: 120, height: 40), size: 30, color: .white, weight: .semibold)
            text(content.phase, rect: CGRect(x: 156, y: 26, width: 456, height: 36), size: 25,
                 color: UIColor(red: 0.52, green: 0.67, blue: 1, alpha: 1))
            text(String(content.question.prefix(70)), rect: CGRect(x: 28, y: 80, width: 584, height: 66),
                 size: 25, color: .lightGray)
            let reply = content.reply.count > 96 ? "…" + content.reply.suffix(96) : content.reply
            text(reply, rect: CGRect(x: 28, y: 154, width: 584, height: 220), size: 28, color: .white)
        }.cgImage
    }
}

extension ConversationFloatingWindow: @preconcurrency AVPictureInPictureControllerDelegate,
                                      @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        startTimeout?.cancel()
        handle(.didStart)
        onStarted?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) { failStart() }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        handle(.didStop)
        onClosed?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        // A deliberate user pause still stops the task; a pause caused by a
        // system interruption (incoming call, Siri) must not terminate the
        // running task — the machine checks the interruption flag.
        handle(playing ? .systemInterruptionEnded : .userPaused)
        renderFrame()
        pictureInPictureController.invalidatePlaybackState()
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool { paused }
    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

struct ConversationFloatingSource: UIViewRepresentable {
    let controller: ConversationFloatingWindow
    func makeUIView(context: Context) -> FloatingSourceView {
        let view = FloatingSourceView(displayLayer: controller.displayLayer)
        controller.attach()
        return view
    }
    func updateUIView(_ uiView: FloatingSourceView, context: Context) {}
}

final class FloatingSourceView: UIView {
    private let displayLayer: AVSampleBufferDisplayLayer
    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        layer.addSublayer(displayLayer)
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }
}
