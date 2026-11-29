import Security
import SwiftUI
import UIKit
import XueCore

// MARK: - Shared storage locations

/// Single source for the app's Application Support directory so history,
/// settings, and diagnostics read and write the same place.
enum AppStorageLocations {
    static var applicationSupportDirectory: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = base.appendingPathComponent("xue", isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static let settingsStore = ModelSettingsFileStore(directory: applicationSupportDirectory)
}

// MARK: - Keychain-backed credential storage

enum CredentialBindingCoordinator {
    private static let lock = NSRecursiveLock()

    static func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

/// Stores the model service credential in the device Keychain. The credential
/// never enters UserDefaults, logs, or model request payloads.
struct KeychainCredentialStore {
    static let pendingServiceEndpointBinding = "xue:credential-update-pending"

    private let service = "app.xue.mobile.model-credential"
    private let account = "default"

    func save(_ secret: String) throws {
        let normalizedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSecret.isEmpty, let data = normalizedSecret.data(using: .utf8) else {
            throw NSError(domain: "KeychainCredentialStore", code: 1)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        // Replace in place so a rejected update never deletes the working credential.
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw NSError(domain: "KeychainCredentialStore", code: Int(updateStatus))
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw NSError(domain: "KeychainCredentialStore", code: Int(addStatus))
        }
    }

    func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func load(for settings: ModelServiceSettings) -> String? {
        CredentialBindingCoordinator.withLock {
            guard let currentSettings = AppStorageLocations.settingsStore.load(),
                  currentSettings.endpointURLString == settings.endpointURLString,
                  currentSettings.credentialIsBound,
                  let credential = load(), !credential.isEmpty else {
                return nil
            }
            return credential
        }
    }

    func delete() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: "KeychainCredentialStore", code: Int(status))
        }
    }
}

/// Bridges the Keychain into the core credential provider boundary.
struct KeychainCredentialProvider: ModelCredentialProvider {
    private static let settingsStore = AppStorageLocations.settingsStore
    let store = KeychainCredentialStore()

    func currentCredential(for endpointURL: URL) async -> String? {
        guard let settings = Self.settingsStore.load(),
              endpointURL.absoluteString == settings.endpointURLString else {
            return nil
        }
        return store.load(for: settings)
    }
}

// MARK: - Model settings (stage C configuration + stage D diagnostics)

struct ModelSettingsView: View {
    private static let settingsStore = AppStorageLocations.settingsStore

    @State private var endpointText: String
    @State private var modelIdentifierText: String
    @State private var serviceSelection: ModelServiceProtocol = .defaultValue
    @State private var probedModelIDs: [String]?
    @State private var probingModels = false
    @State private var credentialText = ""
    @State private var credentialExists = KeychainCredentialStore().load() != nil
    @State private var includeScreenshot: Bool
    @State private var statusMessage: String?
    @State private var probeFindings: [BridgeProbe.Finding] = []
    @State private var sessionFacts: [String: String] = [:]
    @State private var probeSummary: String?
    @State private var probeRunning = false
    @State private var connectionTesting = false
    @State private var connectionResult: String?
    @State private var settingsNotice: String?

    init() {
        let loaded = Self.settingsStore.load()
        _endpointText = State(initialValue: loaded?.endpointURLString ?? "")
        _modelIdentifierText = State(initialValue: loaded?.modelIdentifier ?? "")
        _serviceSelection = State(initialValue: loaded?.serviceProtocol ?? .defaultValue)
        _includeScreenshot = State(initialValue: loaded?.includeScreenshot ?? false)
    }

    /// The preset whose endpoint currently matches the form; a preset chip is
    /// selected only while the user has not hand-edited the endpoint away
    /// from it.
    private var matchedPreset: ModelServicePreset? {
        ModelServicePresets.all.first { $0.endpoint == endpointText.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Curated list first (offline), probed list overrides when a probe
    /// succeeded — the dsh two-level catalog pattern.
    private var modelCandidates: [String] {
        if let probedModelIDs { return probedModelIDs }
        return matchedPreset?.knownModelIDs ?? []
    }

    /// The probe runs facts-only (framework load attempts, class registration,
    /// session, read, tap). It runs on a background thread — the session's
    /// completion callbacks may be dispatched to the main queue, so the probe
    /// must never block it — and reports when finished.
    /// The automation-bridge diagnostics row reads the probe's real session
    /// facts; before a probe has run it honestly says so instead of asserting
    /// any conclusion about the system.
    private static func automationBridgeSummary(_ facts: [String: String]) -> String {
        if facts.isEmpty { return "未运行探针；运行后显示实测结果" }
        if let skipped = facts["skipped"] { return skipped }
        return facts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "；")
    }

    private func runProbe() {
        guard !probeRunning else { return }
        probeRunning = true
        probeFindings = []
        sessionFacts = [:]
        probeSummary = nil
        UIAccessibility.post(notification: .announcement, argument: "正在运行桥接探针。")
        Task.detached(priority: .userInitiated) {
            let report = BridgeProbe.run()
            await MainActor.run {
                probeFindings = report.loadFindings
                sessionFacts = report.sessionEstablishment
                let summary = BridgeProbe.summary(report)
                probeSummary = summary
                probeRunning = false
                UIAccessibility.post(notification: .announcement, argument: summary)
            }
        }
    }

    /// Verifies the saved endpoint, model, and credential together with one
    /// minimal request following the configured protocol. The result text
    /// never contains the credential.
    private func testConnection() {
        guard !connectionTesting else { return }
        connectionTesting = true
        connectionResult = nil
        UIAccessibility.post(notification: .announcement, argument: "正在测试模型服务连接。")
        Task {
            defer { connectionTesting = false }
            guard let settings = Self.settingsStore.load(),
                  let url = URL(string: settings.endpointURLString),
                  let credential = KeychainCredentialStore().load(for: settings) else {
                connectionResult = "\(Date()) 连接测试: 请先保存服务配置，并确认凭据与服务配置匹配。"
                return
            }
            connectionResult = await AppModel.connectionTestLine(
                topic: "连接测试",
                url: url,
                model: settings.modelIdentifier,
                credential: credential,
                serviceProtocol: settings.serviceProtocol
            )
        }
    }

    private func applyPreset(_ preset: ModelServicePreset) {
        serviceSelection = preset.serviceProtocol
        endpointText = preset.endpoint
        modelIdentifierText = preset.defaultModelID
        probedModelIDs = nil
        setStatusMessage("已选择 \(preset.name)；请输入该服务的 API key 并保存。")
    }

    /// Fetches the provider's live model list with the protocol-appropriate
    /// auth header. Falls back silently to the curated preset list.
    private func fetchModelList() {
        guard !probingModels else { return }
        let endpoint = endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ModelServiceEndpointValidator.validatedEndpointString(from: endpoint) != nil else {
            setStatusMessage("请先填写有效的 HTTPS 服务地址，再获取模型列表。")
            return
        }
        probingModels = true
        UIAccessibility.post(notification: .announcement, argument: "正在获取模型列表。")
        let typedCredential = credentialText.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { probingModels = false }
            // The stored credential may only travel to the endpoint it is
            // bound to; a hand-edited form gets the typed credential or none.
            var key = typedCredential
            if key.isEmpty, let settings = Self.settingsStore.load(),
               settings.endpointURLString == endpoint,
               settings.serviceProtocol == serviceSelection {
                key = KeychainCredentialStore().load(for: settings) ?? ""
            }
            let ids = await ModelListProbe.fetchModelIDs(
                endpoint: endpoint,
                serviceProtocol: serviceSelection,
                credential: key,
                transport: AppModel.modelHTTPTransport
            )
            if let ids {
                probedModelIDs = ids
                setStatusMessage("已获取 \(ids.count) 个模型；可从列表选择或手动填写。")
            } else {
                setStatusMessage("获取模型列表失败；可改用内置列表或手动填写模型标识。")
            }
        }
    }

    @ViewBuilder
    private var modelCandidatesBar: some View {
        HStack(spacing: 10) {
            Button {
                fetchModelList()
            } label: {
                Group {
                    if probingModels {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在获取模型列表…")
                        }
                    } else {
                        Text("获取模型列表")
                    }
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .disabled(probingModels)
            if !modelCandidates.isEmpty {
                Menu {
                    ForEach(modelCandidates.prefix(40), id: \.self) { modelID in
                        Button(modelID) {
                            modelIdentifierText = modelID
                        }
                    }
                } label: {
                    Text("从列表选择（\(min(modelCandidates.count, 40))）")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                }
                .accessibilityLabel("从模型列表选择")
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let settingsNotice {
                    Text(settingsNotice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                        .padding(.top, 8)
                }

                sectionLabel("常用服务")
                settingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        // Preset chips (dsh/Magpie pattern): tapping one fills
                        // protocol + endpoint + default model; only the API
                        // key remains to be entered.
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(ModelServicePresets.all) { preset in
                                    Button {
                                        applyPreset(preset)
                                    } label: {
                                        Text(preset.name)
                                            .font(.footnote.weight(.medium))
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 8)
                                            .background(
                                                matchedPreset?.id == preset.id
                                                    ? AnyShapeStyle(XGDesign.accent.opacity(0.15))
                                                    : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(matchedPreset?.id == preset.id ? XGDesign.accent : Color.primary)
                                    .accessibilityLabel("使用预设 \(preset.name)")
                                }
                            }
                        }
                        Text("点选服务后只需填入 API key；地址与模型会自动填好，可随时更改。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                sectionLabel("服务配置")
                settingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        configField(
                            TextField("服务地址（https://…）", text: $endpointText)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: endpointText) { _, _ in
                                    // Hand edits leave the preset; the chips
                                    // above must not keep claiming it.
                                    probedModelIDs = nil
                                }
                        )
                        .accessibilityLabel("模型服务地址")
                        .accessibilityHint("仅支持 HTTPS；不要将凭据放在主机名、URL 路径或查询参数中。查询参数仅允许日期格式的 api-version，凭据请单独存入钥匙串。")
                        Picker("协议", selection: $serviceSelection) {
                            ForEach(ModelServiceProtocol.allCases, id: \.self) { protocolOption in
                                Text(protocolOption.displayName).tag(protocolOption)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityHint("自定义服务需要选择协议；常用服务预设会自动选择。")
                        .onChange(of: serviceSelection) { _, _ in
                            // A probed list belongs to one protocol's endpoint
                            // shape; switching protocols invalidates it.
                            probedModelIDs = nil
                        }
                        configField(
                            TextField("模型标识（如 gpt-4o-mini）", text: $modelIdentifierText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        )
                        .accessibilityLabel("模型标识")
                        .accessibilityHint("最多128个 ASCII 字符，仅支持字母、数字以及点、下划线、冒号、斜线和连字符；会随请求发送，不要填写凭据或任务内容。")
                        modelCandidatesBar
                        configField(
                            SecureField(credentialExists ? "凭据已存入钥匙串" : "凭据（存入钥匙串）", text: $credentialText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        )
                        .accessibilityLabel("模型服务凭据")
                        .accessibilityValue(credentialExists ? "已存入钥匙串" : "尚未存储")
                        .accessibilityHint(credentialFieldHint)
                        Toggle("允许随请求上传截图", isOn: $includeScreenshot)
                            .accessibilityLabel("允许随请求上传截图")
                            .accessibilityHint("截图未经像素级脱敏，可能包含系统未识别的内容；检测到敏感界面元素时本次请求不会附截图。")
                    }
                }

                settingsCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            save()
                        } label: {
                            Text("保存配置")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(hasRequiredSettingsInput
                                    ? AnyShapeStyle(Color.white)
                                    : AnyShapeStyle(Color(uiColor: .secondaryLabel)))
                                .background(hasRequiredSettingsInput
                                    ? AnyShapeStyle(XGDesign.accent)
                                    : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)),
                                    in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasRequiredSettingsInput)
                        if credentialExists {
                            Button("删除凭据", role: .destructive) {
                                do {
                                    try KeychainCredentialStore().delete()
                                    credentialExists = false
                                    credentialText = ""
                                    setStatusMessage("已删除钥匙串中的凭据。")
                                } catch {
                                    let code = (error as NSError).code
                                    setStatusMessage("删除凭据失败（Keychain 错误码 \(code)）；当前仍按已存储处理，请重试。")
                                }
                            }
                        }
                        Button("清除已保存配置", role: .destructive) {
                            guard Self.settingsStore.clear() else {
                                settingsNotice = Self.settingsStore.lastPersistenceError
                                setStatusMessage("清除配置失败；本地文件仍保留，请重试。")
                                return
                            }
                            endpointText = ""
                            modelIdentifierText = ""
                            serviceSelection = .defaultValue
                            probedModelIDs = nil
                            includeScreenshot = false
                            settingsNotice = nil
                            setStatusMessage("已清除本地保存的服务配置（不影响钥匙串中的凭据）。")
                        }
                        if let statusMessage {
                            Text(statusMessage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, XGDesign.gap)

                sectionLabel("数据说明")
                settingsCard {
                    Text("对话和界面元素文本会发送到你配置的模型服务；不要粘贴密码、验证码或密钥。截图未经像素级脱敏，仅在开启上方开关时上传。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        // The full data-handling disclosure stays available to
                        // VoiceOver.
                        .accessibilityHint("对话在本机最多保留 50 个会话、30 天，可在对话历史删除。截图可能包含系统未识别的敏感内容；检测到敏感元素时本次请求不附截图，任务会暂停并请求确认。")
                }

                sectionLabel("诊断")
                settingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        diagnosticsRow("自动化桥接", value: Self.automationBridgeSummary(sessionFacts))
                        diagnosticsRow("模型服务", value: configuredSummary)
                        diagnosticsRow("系统版本", value: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
                        diagnosticsRow("机型", value: UIDevice.current.model)

                        if let probeSummary {
                            Text(probeSummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(probeFindings) { finding in
                            Text("\(finding.path)：\(finding.outcome)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            runProbe()
                        } label: {
                            Group {
                                if probeRunning {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text("正在运行桥接探针…")
                                    }
                                } else {
                                    Text("重新运行桥接探针")
                                }
                            }
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                        .accessibilityLabel(probeRunning ? "正在运行桥接探针" : "运行桥接探针")
                        .disabled(probeRunning)

                        Button {
                            testConnection()
                        } label: {
                            Group {
                                if connectionTesting {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text("正在测试连接…")
                                    }
                                } else {
                                    Text("测试连接")
                                }
                            }
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                        .accessibilityLabel(connectionTesting ? "正在测试连接" : "测试连接")
                        .disabled(connectionTesting)
                        if let connectionResult {
                            Text(connectionResult)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.horizontal, XGDesign.pageMargin)
            .padding(.bottom, 24)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("模型服务")
        // The probe deliberately does NOT auto-run when the page appears: its
        // runner-daemon session wedges testmanagerd and disturbed concurrent
        // UI-test interactions (device + simulator regressions, 2026-11-12).
        // It runs only when the user (or a test) taps the button above.
        .task {
            // init() already loaded the store, so a load failure is recorded
            // here; the notice clears when the user saves or clears below.
            settingsNotice = Self.settingsStore.lastPersistenceError
            if settingsNotice != nil {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "设置文件无效或读取失败，已按未配置处理；原文件已保留。"
                )
            } else if credentialNeedsBinding {
                setStatusMessage("凭据未与当前服务地址绑定；连接测试和任务请求已阻止。请重新输入凭据并保存。")
            }
        }
        .onChange(of: connectionResult) { _, result in
            guard let result else { return }
            UIAccessibility.post(notification: .announcement, argument: result)
        }
    }

    // MARK: Settings sections

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.leading, 4)
            .padding(.top, XGDesign.sectionSpacing)
            .padding(.bottom, 8)
    }

    private func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
    }

    private func configField<Content: View>(_ content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var hasRequiredSettingsInput: Bool {
        !endpointText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !modelIdentifierText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var credentialNeedsBinding: Bool {
        guard let settings = Self.settingsStore.load() else { return credentialExists }
        return settings.serviceEndpointBinding == KeychainCredentialStore.pendingServiceEndpointBinding
            || (credentialExists && !settings.credentialIsBound)
    }

    private var credentialFieldHint: String {
        if credentialNeedsBinding {
            return "凭据尚未与当前服务地址绑定；请重新输入并保存，完成前不会发送请求。"
        }
        guard credentialExists else {
            return "保存后凭据只存入钥匙串，不会写入配置文件。"
        }
        return "输入新凭据并保存可替换现有凭据；留空则保留当前凭据。"
    }

    private var configuredSummary: String {
        // Read the SAVED state, not the live form fields: the connection
        // test below also loads from the store, so the diagnostics row must
        // describe what a test would actually use (a mismatch would make the
        // row claim configured while the test reports the guard, or vice
        // versa). Cleared/degraded stores therefore read 未配置 here.
        let saved = Self.settingsStore.load()
        let hasEndpoint = !(saved?.endpointURLString.isEmpty ?? true)
        let hasModel = !(saved?.modelIdentifier.isEmpty ?? true)
        let credentialStore = KeychainCredentialStore()
        let hasStoredCredential = credentialStore.load()?.isEmpty == false
        let hasCredential = saved.map { credentialStore.load(for: $0) != nil } ?? false
        switch (hasEndpoint, hasModel, hasCredential) {
        case (true, true, true):
            return "已配置（凭据在钥匙串）"
        case (true, true, false):
            if saved?.serviceEndpointBinding == KeychainCredentialStore.pendingServiceEndpointBinding {
                return "凭据配置待完成"
            }
            return hasStoredCredential ? "凭据需与服务地址重新确认" : "地址与模型已保存，凭据未存"
        case (false, false, false):
            return "未配置"
        default:
            return "配置不完整"
        }
    }

    private func diagnosticsRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
    }

    private func setStatusMessage(_ message: String) {
        statusMessage = message
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func save() {
        CredentialBindingCoordinator.withLock { saveWhileBindingLocked() }
    }

    private func saveWhileBindingLocked() {
        guard let endpoint = validatedEndpointString() else {
            setStatusMessage("请输入有效的 HTTPS 服务地址；不要将密钥或令牌写入 URL，请单独存入钥匙串。")
            return
        }
        guard let modelIdentifier = ModelIdentifierValidator.validatedModelIdentifier(from: modelIdentifierText) else {
            setStatusMessage("模型标识格式无效：最多128个 ASCII 字符，仅支持字母、数字及常见模型命名符号，且不能包含凭据或令牌形态。")
            return
        }

        let credential = credentialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let credentialStore = KeychainCredentialStore()
        let previousSettings = Self.settingsStore.load()
        let previousCredential = credentialStore.load()
        let proposedSettings = ModelServiceSettings(
            endpointURLString: endpoint,
            modelIdentifier: modelIdentifier,
            includeScreenshot: includeScreenshot,
            serviceProtocol: serviceSelection
        )
        let bindingValue = proposedSettings.serviceBindingValue
        let canReuseCredential = proposedSettings.canReuseCredential(
            from: previousSettings,
            hasStoredCredential: previousCredential?.isEmpty == false
        )
        if credential.isEmpty,
           previousCredential != nil,
           !canReuseCredential {
            setStatusMessage("服务配置已更改或现有凭据未绑定到该配置。请重新输入凭据并保存，避免将旧凭据发送到其他服务。")
            return
        }

        if credential.isEmpty {
            let binding = canReuseCredential ? bindingValue : nil
            do {
                try Self.settingsStore.save(ModelServiceSettings(
                    endpointURLString: endpoint,
                    modelIdentifier: modelIdentifier,
                    includeScreenshot: includeScreenshot,
                    serviceEndpointBinding: binding,
                    serviceProtocol: serviceSelection
                ))
            } catch {
                settingsNotice = Self.settingsStore.lastPersistenceError
                setStatusMessage("配置保存失败：\(error.localizedDescription)。")
                return
            }
        } else {
            let pendingSettings = ModelServiceSettings(
                endpointURLString: endpoint,
                modelIdentifier: modelIdentifier,
                includeScreenshot: includeScreenshot,
                serviceEndpointBinding: KeychainCredentialStore.pendingServiceEndpointBinding,
                serviceProtocol: serviceSelection
            )
            do {
                try Self.settingsStore.save(pendingSettings)
            } catch {
                settingsNotice = Self.settingsStore.lastPersistenceError
                setStatusMessage("配置保存失败：\(error.localizedDescription)。")
                return
            }

            do {
                try credentialStore.save(credential)
                credentialExists = true
            } catch {
                let rollbackSucceeded: Bool
                if let previousSettings {
                    do {
                        try Self.settingsStore.save(previousSettings)
                        rollbackSucceeded = true
                    } catch {
                        settingsNotice = Self.settingsStore.lastPersistenceError
                        rollbackSucceeded = false
                    }
                } else {
                    rollbackSucceeded = false
                }

                if rollbackSucceeded, let previousSettings {
                    settingsNotice = nil
                    let priorState = credentialStore.load(for: previousSettings) == nil
                        ? "原配置已恢复，但没有可匹配的凭据。"
                        : "原配置和凭据仍可用。"
                    setStatusMessage("凭据更新失败（Keychain 错误 \(error)）；\(priorState)")
                } else {
                    setStatusMessage("凭据更新失败（Keychain 错误 \(error)），配置仍标记为待确认；为避免凭据发往错误服务，连接测试与任务请求已阻止。请重新保存配置和凭据。")
                }
                return
            }

            do {
                try Self.settingsStore.save(ModelServiceSettings(
                    endpointURLString: endpoint,
                    modelIdentifier: modelIdentifier,
                    includeScreenshot: includeScreenshot,
                    serviceEndpointBinding: bindingValue,
                    serviceProtocol: serviceSelection
                ))
            } catch {
                settingsNotice = Self.settingsStore.lastPersistenceError
                setStatusMessage("凭据已更新，但服务配置未完成保存；为避免凭据发往错误服务，连接测试与任务请求已阻止。请再次保存配置。")
                return
            }
        }

        settingsNotice = nil
        endpointText = endpoint
        modelIdentifierText = modelIdentifier
        credentialText = ""
        setStatusMessage("已保存。")
    }

    private func validatedEndpointString() -> String? {
        ModelServiceEndpointValidator.validatedEndpointString(from: endpointText)
    }
}

// MARK: - Preparation guide (stage D onboarding copy)

/// Status label and tint in one place so the readiness list, the guide, and
/// diagnostics always word states the same way (§8.4).
enum PreparationStatusPresentation {
    static func label(_ status: PreparationStatus) -> String {
        switch status {
        case .available: return "可用"
        case .responded: return "已响应"
        case .notYetVerified: return "未验证"
        case .notImplemented: return "未实现"
        case .notConfigured: return "未配置"
        case .failed: return "检查失败"
        }
    }

    static func tint(_ status: PreparationStatus) -> Color {
        // The home checklist and preparation guide share these status colors.
        switch status {
        case .available: return XGDesign.ok
        case .responded: return XGDesign.accent
        case .notYetVerified, .notImplemented, .notConfigured: return Color(uiColor: .secondaryLabel)
        case .failed: return .red
        }
    }
}

struct PreparationGuideView: View {
    let checklist: PreparationChecklist

    var body: some View {
        // Keep every preparation row in the accessibility tree.
        ScrollView {
            VStack(alignment: .leading, spacing: XGDesign.sectionSpacing) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("使用前准备")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, 4)
                    VStack(spacing: 0) {
                        ForEach(Array(checklist.items.enumerated()), id: \.element.id) { index, item in
                            guideRow(index: index, item: item)
                            if item.id != checklist.items.last?.id {
                                Divider().padding(.leading, 54)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("系统认证限制")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, 4)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("首次使用、锁屏和手机重启后，系统可能要求重新认证；需要认证或输入密码时请在系统界面完成。雪糕不代管解锁密码，也不承诺绕过系统认证。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("准备状态逐项显示：某一项可用不代表其余项已完成；安装、签名、配对与连接的实际可用性以目标 iPhone 实测为准。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, XGDesign.pageMargin)
            .padding(.vertical, 8)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("准备引导")
    }

    private func guideRow(index: Int, item: PreparationItem) -> some View {
        HStack(alignment: .center, spacing: 12) {
            // Step number in the same 26pt glyph-circle vocabulary as the
            // home checklist rows (decorative).
            ZStack {
                Circle()
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(width: 26, height: 26)
                Text("\(index + 1)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text("第 \(index + 1) 步：\(item.title)")
                    .font(.subheadline.weight(.medium))
                Text(guideDetail(for: item))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(item.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(PreparationStatusPresentation.label(item.status))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(PreparationStatusPresentation.tint(item.status))
                        .monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func guideDetail(for item: PreparationItem) -> String {
        switch item.capability {
        case .developerSupportFiles:
            return "在系统设置中开启开发者模式并安装所需支持文件；此步需要你在系统界面操作。"
        case .pairingData:
            return "按系统支持的方式完成配对，资料由系统安全保存；更新或重装后的恢复条件以实测为准。"
        case .localConnection:
            return "建立手机本地的回环通道；日常使用不依赖电脑常驻服务。"
        case .automationSession:
            return "建立自动化会话后才能读取和操作其他 App。能否建立取决于系统与设备状态，以右侧实时状态和最近一次检查的阶段码为准。"
        case .crossAppReading:
            return "在目标 App 上实测读取；无障碍树、截图与文字识别来源会分别显示状态。"
        case .deviceInput:
            return "先在受控场景实测点击、文本输入等无害操作，再用于真实任务。"
        case .modelService:
            return "在“模型服务设置”中配置服务地址、模型与凭据；凭据只存入钥匙串。"
        }
    }
}

// MARK: - Task history (stage C records + stage D record management)

struct TaskHistoryView: View {
    let store: TaskHistoryStore
    @State private var records: [TaskRecord] = []
    @State private var hasLoaded = false
    @State private var confirmingHistoryReset = false

    @State private var persistenceNotice: String?
    @State private var unpersistedIDs: Set<UUID> = []

    var body: some View {
        Group {
            if !hasLoaded {
                ProgressView("正在加载历史记录…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemGroupedBackground))
            } else if records.isEmpty && persistenceNotice == nil {
                // v5 empty state: one centered card on the grouped background.
                ScrollView {
                    VStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(Color(uiColor: .tertiarySystemFill))
                                .frame(width: 44, height: 44)
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityHidden(true)
                        Text("暂无任务记录。")
                            .font(.subheadline.weight(.medium))
                        Text("完成任务后会在这里留下简明记录。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 140)
                }
                .background(Color(uiColor: .systemGroupedBackground))
            } else {
                // Use footnote disclosures and one card per record,
                // matching the preparation guide and conversation history.
                // A plain ScrollView (not a lazy List) so every record is in
                // the accessibility tree; deletion moved from List swipe
                // actions to an in-row trash button.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let persistenceNotice {
                            Text(persistenceNotice)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                                .padding(.top, 8)
                        }
                        Text("记录仅存本机；系统备份可能包含副本。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 4)
                            .padding(.top, 14)
                        if records.isEmpty {
                            Text("暂无任务记录。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.top, 14)
                            if persistenceNotice != nil {
                                Button("清空本机历史", role: .destructive) {
                                    confirmingHistoryReset = true
                                }
                                .accessibilityHint("确认后将用空历史替换当前文件，删除操作无法撤销。")
                                .padding(.top, 10)
                            }
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                                    recordCard(record)
                                    if index < records.count - 1 {
                                        Divider().padding(.leading, 16)
                                    }
                                }
                            }
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                            .padding(.top, 10)
                        }
                    }
                    .padding(.horizontal, XGDesign.pageMargin)
                    .padding(.bottom, 20)
                }
            }
        }
        .navigationTitle("任务历史")
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog(
            "清空本机历史？",
            isPresented: $confirmingHistoryReset,
            titleVisibility: .visible
        ) {
            Button("清空并重新开始", role: .destructive) {
                Task {
                    await store.deleteAll()
                    await reload()
                    if persistenceNotice == nil {
                        UIAccessibility.post(notification: .announcement, argument: "已清空本机任务历史。")
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会删除雪糕当前保存在本机的历史记录；系统备份中的既有副本不会由此操作清除。无法读取的历史文件也会被空记录替换；此操作无法在 App 内撤销。")
        }
    }

    private func recordCard(_ record: TaskRecord) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                Text(record.taskDescription)
                    .font(.body.weight(.medium))
                Text(statusText(record.status))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if unpersistedIDs.contains(record.id) {
                    Text("未保存到文件")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .accessibilityLabel("这条记录还在内存里，写入文件失败")
                }
                Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("开始时间 \(record.startedAt.formatted(date: .complete, time: .shortened))")
                ForEach(record.steps) { step in
                    Text("第 \(step.index) 步：\(step.actionSummary)｜\(step.deliverySummary ?? "未执行")｜\(step.outcomeSummary)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Task {
                    let deleted = await store.delete(id: record.id)
                    await reload(announcePersistenceError: deleted)
                    if !deleted {
                        UIAccessibility.post(
                            notification: .announcement,
                            argument: "删除历史记录失败，记录仍保留在本机。"
                        )
                    }
                }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("删除这条记录")
            .accessibilityHint("从雪糕本机列表中删除；若记录已包含在系统备份中，备份副本不会一并删除。")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func reload(announcePersistenceError: Bool = true) async {
        records = await store.allRecords()
        unpersistedIDs = await store.unpersistedRecordIDs
        let previousNotice = persistenceNotice
        if let error = await store.lastPersistenceError {
            let notice = error.hasPrefix("删除历史记录失败")
                ? error
                : "历史记录文件读取或写入失败；当前列表显示可用记录：\(error)"
            persistenceNotice = notice
            if announcePersistenceError, notice != previousNotice {
                let announcement = error.hasPrefix("删除历史记录失败")
                    ? "删除历史记录失败，记录仍保留在本机。"
                    : "历史记录文件读取或写入失败。"
                UIAccessibility.post(notification: .announcement, argument: announcement)
            }
        } else {
            persistenceNotice = nil
        }
        hasLoaded = true
    }

    private func statusText(_ status: TaskFinishStatus) -> String {
        switch status {
        case .completed:
            return "已完成"
        case let .notAchieved(reason):
            return "未达成：\(reason)"
        case let .unconfirmed(reason):
            return "无法确认：\(reason)"
        case let .rejected(reason):
            return "已拒绝：\(reason)"
        case let .stopped(reason):
            return "已停止：\(reason)"
        case let .budgetExhausted(reason):
            return "预算耗尽：\(reason)"
        }
    }
}
