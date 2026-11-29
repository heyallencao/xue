import Foundation

public enum PreparationCapability: String, CaseIterable, Hashable, Sendable, Identifiable {
    case developerSupportFiles
    case pairingData
    case localConnection
    case automationSession
    case crossAppReading
    case deviceInput
    case modelService

    public var id: String { rawValue }
}

public enum PreparationStatus: Equatable, Sendable {
    case available
    case responded
    case notYetVerified
    case notImplemented
    case notConfigured
    case failed(String)
}

public struct PreparationItem: Equatable, Identifiable, Sendable {
    public let capability: PreparationCapability
    public let title: String
    public let detail: String
    public let status: PreparationStatus

    public var id: PreparationCapability { capability }

    public init(
        capability: PreparationCapability,
        title: String,
        detail: String,
        status: PreparationStatus
    ) {
        self.capability = capability
        self.title = title
        self.detail = detail
        self.status = status
    }
}

/// One source of truth for the preparation requirements shown by the app.
public struct PreparationChecklist: Equatable, Sendable {
    public private(set) var items: [PreparationItem]

    private init(items: [PreparationItem]) {
        self.items = items
    }

    public static var initial: PreparationChecklist {
        PreparationChecklist(items: [
            PreparationItem(
                capability: .developerSupportFiles,
                title: "开发者模式与支持文件",
                detail: "需在目标 iPhone 检查",
                status: .notYetVerified
            ),
            PreparationItem(
                capability: .pairingData,
                title: "配对资料",
                detail: "手机端准备路径未验证",
                status: .notYetVerified
            ),
            PreparationItem(
                capability: .localConnection,
                title: "本地连接",
                detail: "手机本地通道尚未实现",
                status: .notImplemented
            ),
            PreparationItem(
                capability: .automationSession,
                title: "自动化会话",
                detail: "iOS 桥接尚未接入",
                status: .notImplemented
            ),
            PreparationItem(
                capability: .crossAppReading,
                title: "跨 App 读取",
                detail: "自动化桥接尚未接入",
                status: .notImplemented
            ),
            PreparationItem(
                capability: .deviceInput,
                title: "输入与系统导航",
                detail: "设备驱动尚未接入",
                status: .notImplemented
            ),
            PreparationItem(
                capability: .modelService,
                title: "模型服务",
                detail: "需要有效的服务地址、模型和匹配凭据",
                status: .notConfigured
            )
        ])
    }

    public var availableCount: Int {
        items.filter { $0.status == .available }.count
    }

    public var totalCount: Int { items.count }

    public var isReady: Bool {
        totalCount > 0 && availableCount == totalCount
    }

    /// Records an observation probe without treating a response as proof of cross-app access.
    public mutating func recordObservationProbe(_ result: ObservationResult) {
        switch result {
        case .available:
            update(
                .crossAppReading,
                status: .responded,
                detail: "当前界面有观察响应；目标 App 跨 App 读取尚未验证"
            )
        case .unavailable(.unsupported):
            update(
                .crossAppReading,
                status: .notImplemented,
                detail: "自动化桥接尚未接入"
            )
        case .unavailable(.cancelled):
            // Cancellation provides no new evidence; retain the previous status.
            break
        case let .unavailable(.empty(source)):
            let label = Self.sourceLabel(source)
            update(
                .crossAppReading,
                status: .failed("empty observation from \(source.rawValue)"),
                detail: "\(label)返回空观察；不能据此确认读取可用"
            )
        case let .unavailable(.failed(source, reason)):
            let sourceDescription = source.map { "（\(Self.sourceLabel($0))）" } ?? ""
            update(
                .crossAppReading,
                status: .failed(reason),
                detail: "检查失败\(sourceDescription)：\(reason)"
            )
        }
    }

    private static func sourceLabel(_ source: ObservationSource) -> String {
        switch source {
        case .accessibilityTree: return "无障碍树"
        case .screenshot: return "截图"
        case .textRecognition: return "文字识别"
        }
    }

    public mutating func update(
        _ capability: PreparationCapability,
        status: PreparationStatus,
        detail: String
    ) {
        guard let index = items.firstIndex(where: { $0.capability == capability }) else { return }
        items[index] = PreparationItem(
            capability: capability,
            title: items[index].title,
            detail: detail,
            status: status
        )
    }

    /// Shows model setup readiness without claiming network connectivity.
    public mutating func updateModelServiceConfiguration(isConfigured: Bool) {
        update(
            .modelService,
            status: isConfigured ? .responded : .notConfigured,
            detail: isConfigured
                ? "服务地址、模型和匹配凭据已保存；真实连通性待验证"
                : "需要有效的服务地址、模型和匹配凭据"
        )
    }
}

/// Maps a device driver's declared capabilities to the user-facing preparation
/// checklist. Mapping only: a declared capability becomes `.responded`
/// (已声明、真机验证待完成), never `.available` — on-device verification must be
/// recorded separately (§8.1). Rows that depend on system state the core cannot
/// see (developer support files, pairing, local connection) are left untouched.
/// Callers apply `recordObservationProbe` after this so probe evidence wins.
public struct PreparationProber: Sendable {
    public init() {}

    public func refresh(
        checklist: PreparationChecklist,
        driver: any DeviceDriver,
        modelServiceConfigured: Bool
    ) -> PreparationChecklist {
        var result = checklist
        let capabilities = driver.capabilities

        let sessionDeclared = capabilities.contains(.openApp)
            || capabilities.contains(.accessibilityRead)
            || capabilities.contains(.tap)
        result.update(
            .automationSession,
            status: sessionDeclared ? .responded : .notImplemented,
            detail: sessionDeclared ? "设备驱动已声明自动化能力；真机会话验证待完成" : "iOS 桥接尚未接入"
        )

        let readingDeclared = capabilities.contains(.accessibilityRead)
            || capabilities.contains(.screenshot)
        result.update(
            .crossAppReading,
            status: readingDeclared ? .responded : .notImplemented,
            detail: readingDeclared ? "设备驱动已声明读取能力；跨 App 读取验证待完成" : "自动化桥接尚未接入"
        )

        let inputDeclared = capabilities.contains(.tap)
            || capabilities.contains(.textInput)
            || capabilities.contains(.keyPress)
            || capabilities.contains(.scroll)
            || capabilities.contains(.swipe)
        result.update(
            .deviceInput,
            status: inputDeclared ? .responded : .notImplemented,
            detail: inputDeclared ? "设备驱动已声明输入能力；受控输入验证待完成" : "设备驱动尚未接入"
        )

        result.updateModelServiceConfiguration(isConfigured: modelServiceConfigured)
        return result
    }
}
