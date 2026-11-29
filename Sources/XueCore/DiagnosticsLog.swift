import Foundation
import os

/// Release-visible structured diagnostics channel (B1).
///
/// Only fixed copy, counts, stage codes, and booleans ever reach this log —
/// never observation text, conversation content, or credentials. DEBUG keeps
/// the richer file channel on top; Release relies on this one, because the
/// DEBUG-only file trap is what voided the 2026-11-16 Release acceptance
/// (取证日志全是 DEBUG-only，旧文件不能证明新 Release 运行过).
public enum DiagnosticsLog {
    private static let logger = Logger(subsystem: "app.xue.mobile", category: "diagnostics")

    public static func log(_ fact: String) {
        logger.log("\(fact, privacy: .public)")
    }
}
