import Foundation

/// Stage-4 bridge probe (runbook). Loads the on-device XCTest frameworks inside
/// the product process and reports facts only: which paths load, whether the
/// runner-daemon session class is registered. It does NOT establish a session
/// and must never be presented as device-automation capability.
enum BridgeProbe {
    struct Finding: Identifiable, Equatable {
        let id = UUID()
        let path: String
        let outcome: String
    }

    struct Report: Equatable {
        let loadFindings: [Finding]
        let sessionClassRegistered: Bool
        let automationFrameworkRegistered: Bool
        let sessionEstablishment: [String: String]
        let ranAt: Date
        var diagnosticsSaved: Bool
    }

    /// Candidate on-device locations for the developer/testing frameworks.
    /// Round 1 (system/developer-disk paths) all failed on iOS 26.4.2; round 2
    /// adds the App-bundle copies embedded by the build phase. A failed load is
    /// a fact worth recording, not an error.
    private static let candidatePaths: [String] = [
        "/Developer/Library/Frameworks/XCTest.framework/XCTest",
        "/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        "/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        "/Developer/Library/PrivateFrameworks/XCUIAutomation.framework/XCUIAutomation",
        "/System/Library/PrivateFrameworks/XCTest.framework/XCTest",
        "/System/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        "/System/Library/PrivateFrameworks/XCUIAutomation.framework/XCUIAutomation",
        // Developer Cryptex (iOS 17+): the on-device copies used without Xcode.
        "/System/Developer/Library/Frameworks/XCTest.framework/XCTest",
        "/System/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        "/System/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        "/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation",
        "/System/Developer/usr/lib/lib_TestingInterop.dylib"
    ]

    /// Order matters: XCTestCore and XCUIAutomation register their @rpath
    /// install names first so XCTest's dependencies resolve to the embedded
    /// copies instead of failing rpath lookup.
    private static let embeddedCandidates: [(label: String, path: String)] = {
        let frameworks = Bundle.main.bundlePath + "/Frameworks"
        return [
            ("embedded-Testing", frameworks + "/Testing.framework/Testing"),
            ("embedded-XCTAutomationSupport", frameworks + "/XCTAutomationSupport.framework/XCTAutomationSupport"),
            ("embedded-XCTestCore", frameworks + "/XCTestCore.framework/XCTestCore"),
            ("embedded-XCTestSupport", frameworks + "/XCTestSupport.framework/XCTestSupport"),
            ("embedded-XCUIAutomation", frameworks + "/XCUIAutomation.framework/XCUIAutomation"),
            ("embedded-XCTest", frameworks + "/XCTest.framework/XCTest")
        ]
    }()

    static func run() -> Report {
        var diagnosticsReady = Self.resetDiagnosticFiles()
        if diagnosticsReady {
            diagnosticsReady = Self.logProgress("probe start")
        }
        var findings: [Finding] = []
        for path in candidatePaths {
            if dlopen(path, RTLD_LAZY) != nil {
                findings.append(Finding(path: path, outcome: "加载成功"))
            } else {
                findings.append(Finding(path: path, outcome: "加载失败"))
            }
        }
        if diagnosticsReady {
            diagnosticsReady = Self.logProgress("system paths probed")
        }
        for candidate in embeddedCandidates {
            let exists = FileManager.default.fileExists(atPath: candidate.path)
            if dlopen(candidate.path, RTLD_LAZY) != nil {
                findings.append(Finding(path: candidate.label, outcome: "加载成功（文件存在=\(exists)）"))
            } else {
                findings.append(Finding(path: candidate.label, outcome: "加载失败（文件存在=\(exists)）"))
            }
        }
        if diagnosticsReady {
            diagnosticsReady = Self.logProgress("embedded paths probed")
        }
        // Session establishment: only attempted after the XCTest stack loads,
        // so the class is registered. Findings contain bounded facts and
        // fixed statuses or error codes, never raw accessibility text.
        var sessionEstablishment: [String: String] = [:]
        if NSClassFromString("XCTRunnerDaemonSession") != nil {
            if diagnosticsReady {
                diagnosticsReady = Self.logProgress("session probe start")
            }
            if diagnosticsReady {
                let readAndTap = XueBridgeSessionProbe.probeReadAndTapReport()
                diagnosticsReady = Self.logProgress("session probe returned \(readAndTap.count) facts")
                for (key, value) in readAndTap.sorted(by: { $0.key < $1.key }) {
                    sessionEstablishment[key] = value
                }
            } else {
                sessionEstablishment["skipped"] = "诊断文件不可用，未运行会话探针"
            }
        } else {
            sessionEstablishment["skipped"] = "XCTRunnerDaemonSession not registered"
        }
        var report = Report(
            loadFindings: findings,
            sessionClassRegistered: NSClassFromString("XCTRunnerDaemonSession") != nil,
            automationFrameworkRegistered: NSClassFromString("XCUIApplication") != nil,
            sessionEstablishment: sessionEstablishment,
            ranAt: Date(),
            diagnosticsSaved: false
        )
        let reportSaved = persist(report)
        report.diagnosticsSaved = diagnosticsReady && reportSaved
        return report
    }

    private static func resetDiagnosticFiles() -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return false
        }
        let progressURL = docs.appendingPathComponent("bridge-progress.txt")
        let reportURL = docs.appendingPathComponent("bridge-probe.txt")
        let progressReady = writeDiagnostics("", to: progressURL, append: false)
        let reportReady = writeDiagnostics("", to: reportURL, append: false)
        return progressReady && reportReady
    }

    /// Creates protected, backup-excluded diagnostic files for the runbook.
    private static func prepareDiagnosticsFile(at url: URL) -> Bool {
        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: url.path
                )
            } else if !fileManager.createFile(
                atPath: url.path,
                contents: Data(),
                attributes: [.protectionKey: FileProtectionType.complete]
            ) {
                return false
            }
            var protectedURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try protectedURL.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    private static func writeDiagnostics(_ text: String, to url: URL, append: Bool) -> Bool {
        guard prepareDiagnosticsFile(at: url) else { return false }
        do {
            let handle = try FileHandle(forWritingTo: url)
            do {
                if append {
                    try handle.seekToEnd()
                } else {
                    try handle.truncate(atOffset: 0)
                }
                try handle.write(contentsOf: Data(text.utf8))
                try handle.close()
                return true
            } catch {
                try? handle.close()
                return false
            }
        } catch {
            return false
        }
    }

    private static func logProgress(_ line: String) -> Bool {
        let entry = "\(Date()) \(line)\n"
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        return writeDiagnostics(entry, to: docs.appendingPathComponent("bridge-progress.txt"), append: true)
    }

    private static func persist(_ report: Report) -> Bool {
        var text = "BridgeProbe \(report.ranAt)\n"
        text += "sessionClass=\(report.sessionClassRegistered) automationClass=\(report.automationFrameworkRegistered)\n"
        for finding in report.loadFindings {
            text += "\(finding.path) → \(finding.outcome)\n"
        }
        if !report.sessionEstablishment.isEmpty {
            text += "-- session establishment --\n"
            for (key, value) in report.sessionEstablishment.sorted(by: { $0.key < $1.key }) {
                text += "\(key) = \(value)\n"
            }
        }
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        return writeDiagnostics(text, to: docs.appendingPathComponent("bridge-probe.txt"), append: false)
    }

    static func summary(_ report: Report) -> String {
        let loaded = report.loadFindings.filter { $0.outcome == "加载成功" }.count
        let session = report.sessionClassRegistered ? "已注册" : "未注册"
        let automation = report.automationFrameworkRegistered ? "已注册" : "未注册"
        let diagnosticsWarning = report.diagnosticsSaved ? "" : "；诊断文件重置或写入失败，旧记录可能仍保留"
        return "探针完成：\(loaded)/\(report.loadFindings.count) 个路径加载成功；XCTRunnerDaemonSession \(session)；XCUIApplication \(automation)\(diagnosticsWarning)。这是加载事实，不代表会话可建立。"
    }
}
