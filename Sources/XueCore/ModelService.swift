import Foundation

/// User-configured model service description. The credential is never stored here;
/// it is fetched through a provider so that secrets stay out of configuration,
/// logs, and request payloads.
public struct ModelServiceConfiguration: Equatable, Sendable {
    public let endpointURL: URL
    public let modelIdentifier: String
    public let serviceProtocol: ModelServiceProtocol

    public init(
        endpointURL: URL,
        modelIdentifier: String,
        serviceProtocol: ModelServiceProtocol = .defaultValue
    ) {
        self.endpointURL = endpointURL
        self.modelIdentifier = modelIdentifier
        self.serviceProtocol = serviceProtocol
    }
}

/// Wire protocol spoken by the model service. One configured service always
/// speaks exactly one protocol (the dsh rule): the preset or custom form
/// decides it, and switching it re-binds the credential.
public enum ModelServiceProtocol: String, Equatable, CaseIterable, Sendable {
    case openAICompletions = "openai-completions"
    case openAIResponses = "openai-responses"
    case anthropicMessages = "anthropic-messages"

    public static let defaultValue = ModelServiceProtocol.openAICompletions

    /// Legacy settings files have no protocol field; they are OpenAI
    /// chat-completions by definition.
    public static func decoded(from raw: String?) -> ModelServiceProtocol {
        raw.flatMap(ModelServiceProtocol.init(rawValue:)) ?? .defaultValue
    }

    public var displayName: String {
        switch self {
        case .openAICompletions: return "OpenAI Chat Completions"
        case .openAIResponses: return "OpenAI Responses"
        case .anthropicMessages: return "Anthropic Messages"
        }
    }
}

public protocol ModelCredentialProvider: Sendable {
    /// Returns the credential configured for this endpoint, or nil when unset
    /// or bound to a different endpoint. Implementations should read from
    /// secure storage (Keychain on iOS).
    func currentCredential(for endpointURL: URL) async -> String?
}

// MARK: - Non-secret settings persistence

/// User-configured, non-secret model service settings persisted as a JSON
/// file. Credentials live only in secure storage (Keychain on iOS). The
/// optional serviceEndpointBinding is non-secret metadata used to prevent a
/// credential from being sent to a different or pending endpoint.
public struct ModelServiceSettings: Equatable, Sendable {
    public var endpointURLString: String
    public var modelIdentifier: String
    public var includeScreenshot: Bool
    public var serviceEndpointBinding: String?
    public var protocolRaw: String

    public init(
        endpointURLString: String,
        modelIdentifier: String,
        includeScreenshot: Bool,
        serviceEndpointBinding: String? = nil,
        serviceProtocol: ModelServiceProtocol = .defaultValue
    ) {
        self.endpointURLString = endpointURLString
        self.modelIdentifier = modelIdentifier
        self.includeScreenshot = includeScreenshot
        self.serviceEndpointBinding = serviceEndpointBinding
        self.protocolRaw = serviceProtocol.rawValue
    }

    public var serviceProtocol: ModelServiceProtocol {
        get { ModelServiceProtocol.decoded(from: protocolRaw) }
        set { protocolRaw = newValue.rawValue }
    }

    /// Compound non-secret binding value: protocol + endpoint, so a stored
    /// credential is never reused after a protocol or endpoint switch.
    public var serviceBindingValue: String {
        "\(protocolRaw)|\(endpointURLString)"
    }

    /// True when the stored binding matches exactly this protocol + endpoint.
    /// Files bound before the protocol field existed stored the bare endpoint;
    /// those credentials stay valid for their saved endpoint under the default
    /// protocol, so an app upgrade never invalidates a working key. The update
    /// pending marker and any other value remain unbound.
    public var credentialIsBound: Bool {
        serviceEndpointBinding == serviceBindingValue
            || serviceEndpointBinding == endpointURLString
    }

    /// A blank credential field may retain an existing key only for the same
    /// saved endpoint and protocol, including legacy bare-endpoint bindings.
    /// Binding metadata alone must never create a binding without a stored key.
    public func canReuseCredential(
        from previousSettings: ModelServiceSettings?,
        hasStoredCredential: Bool
    ) -> Bool {
        guard hasStoredCredential, let previousSettings else { return false }
        return previousSettings.credentialIsBound
            && previousSettings.endpointURLString == endpointURLString
            && previousSettings.protocolRaw == protocolRaw
    }

    private enum CodingKeys: String, CodingKey {
        case endpointURLString, modelIdentifier, includeScreenshot
        case serviceEndpointBinding
        case protocolRaw = "serviceProtocol"
    }
}

extension ModelServiceSettings: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        endpointURLString = try container.decode(String.self, forKey: .endpointURLString)
        modelIdentifier = try container.decode(String.self, forKey: .modelIdentifier)
        includeScreenshot = try container.decode(Bool.self, forKey: .includeScreenshot)
        serviceEndpointBinding = try container.decodeIfPresent(String.self, forKey: .serviceEndpointBinding)
        // Files written before the protocol field existed are OpenAI
        // chat-completions; an unknown raw value decodes to the default too
        // (the file store surfaces no error for it).
        protocolRaw = ModelServiceProtocol.decoded(
            from: try container.decodeIfPresent(String.self, forKey: .protocolRaw)
        ).rawValue
    }
}

public enum ModelServiceEndpointValidator {
    private static let credentialQueryNames: Set<String> = [
        "key", "api_key", "apikey", "x_api_key", "access_token", "accesstoken",
        "auth_token", "authtoken", "token", "refresh_token", "refreshtoken",
        "id_token", "idtoken", "auth", "authorization", "password",
        "secret", "credential", "client_secret", "clientsecret", "signature", "sig"
    ]
    private static let allowedPathCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private static let credentialPathMarkers = [
        "apikey", "accesskey", "token", "secret", "credential", "password",
        "authorization", "bearer", "signature"
    ]

    /// Bounds URL components before the string is persisted in the settings file.
    /// Only Azure's non-secret date-form `api-version` query is permitted.
    public static func validatedEndpointString(from input: String) -> String? {
        let candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: candidate),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, hasSafeHost(host),
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              components.percentEncodedPath == components.path,
              hasSafePath(components.path),
              hasAllowedQuery(components),
              let url = components.url else {
            return nil
        }

        return url.absoluteString
    }

    private static func hasSafeHost(_ host: String) -> Bool {
        // An IPv6 literal (bracketed or bare) cannot be validated by the
        // label rules below and is not a realistic model endpoint; reject it
        // instead of letting any ":" host bypass the credential-shape checks.
        guard !host.contains(":") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty
                && label.count <= 63
                && !isCredentialLikePathSegment(String(label))
        }
    }

    private static func hasSafePath(_ path: String) -> Bool {
        // Interior empty segments ("//") are rejected: they would make the
        // URL-shape mirror for the bound client diverge from Pi's own
        // construction. The leading empty segment of an absolute path is
        // normal and stays allowed.
        guard !path.contains("//") else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        return segments.allSatisfy { segment in
            segment.count <= 128
                && segment != "."
                && segment != ".."
                && segment.unicodeScalars.allSatisfy(allowedPathCharacters.contains)
                && !isCredentialLikePathSegment(String(segment))
        }
    }

    private static func isCredentialLikePathSegment(_ segment: String) -> Bool {
        let lowercased = segment.lowercased()
        let normalized = lowercased.filter { $0.isLetter || $0.isNumber }
        if credentialPathMarkers.contains(where: normalized.contains)
            || ["sk-", "pk-", "ghp_", "gho_", "github_pat_", "xox", "akia"].contains(where: lowercased.hasPrefix) {
            return true
        }
        if segment.count >= 40,
           segment.allSatisfy({ $0.isLetter || $0.isNumber }),
           segment.contains(where: \.isLetter),
           segment.contains(where: \.isNumber) {
            return true
        }
        let tokenParts = segment.split(separator: ".")
        return tokenParts.count == 3 && tokenParts.allSatisfy { $0.count >= 8 }
    }

    private static func hasAllowedQuery(_ components: URLComponents) -> Bool {
        guard let query = components.percentEncodedQuery else { return true }
        guard !query.contains("%"),
              let items = components.queryItems,
              items.count == 1,
              items[0].name.lowercased() == "api-version",
              isDateVersion(items[0].value) else {
            return false
        }
        return !isCredentialQueryName(items[0].name)
    }

    private static func isDateVersion(_ value: String?) -> Bool {
        guard let value else { return false }
        let components = value.split(separator: "-", omittingEmptySubsequences: false)
        guard components.count == 3 || components.count == 4,
              components[0].count == 4,
              components[1].count == 2,
              components[2].count == 2,
              components[0].allSatisfy(\.isNumber),
              components[1].allSatisfy(\.isNumber),
              components[2].allSatisfy(\.isNumber) else {
            return false
        }
        return components.count == 3 || components[3] == "preview" || components[3] == "beta"
    }

    /// Treat punctuation and bracket notation as separators, then match credential names at the end.
    /// This catches common forms such as `X-API-Key`, `api_key[]`, and `auth[token]`.
    private static func isCredentialQueryName(_ name: String) -> Bool {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.indices.contains { start in
            credentialQueryNames.contains(words[start...].joined(separator: "_"))
        }
    }
}

public enum ModelIdentifierValidator {
    private static let allowedCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:/-")
    private static let credentialPrefixes = [
        "sk-", "sk_", "pk-", "pk_", "rk-", "rk_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_",
        "github_pat_", "xox", "akia", "aiza", "hf_", "xai-", "xai_", "ya29.", "eyj"
    ]
    private static let credentialMarkers = ["apikey", "accesskey", "accesstoken", "authtoken", "refreshtoken", "idtoken", "clientsecret", "authorization"]
    private static let credentialWords: Set<String> = ["token", "secret", "password", "credential", "bearer", "signature"]

    /// Accepts common provider model names while rejecting free text and common credential shapes.
    public static func validatedModelIdentifier(from input: String) -> String? {
        let candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              candidate.utf8.count <= 128,
              candidate.unicodeScalars.allSatisfy(allowedCharacters.contains),
              candidate.contains(where: \.isLetter),
              let first = candidate.first, first.isLetter || first.isNumber,
              let last = candidate.last, last.isLetter || last.isNumber else {
            return nil
        }
        let namespaceSegments = candidate.split(separator: "/", omittingEmptySubsequences: false)
        guard namespaceSegments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !isCredentialLike(candidate) else {
            return nil
        }
        return candidate
    }

    private static func isCredentialLike(_ identifier: String) -> Bool {
        let lowercased = identifier.lowercased()
        guard !credentialPrefixes.contains(where: lowercased.hasPrefix) else { return true }
        let normalized = lowercased.filter { $0.isLetter || $0.isNumber }
        guard !credentialMarkers.contains(where: normalized.contains) else { return true }
        let words = lowercased.split { !$0.isLetter && !$0.isNumber }
        guard !words.contains(where: { credentialWords.contains(String($0)) }) else { return true }
        let fragments = lowercased.split { !$0.isLetter && !$0.isNumber }
        if fragments.contains(where: { fragment in
            fragment.count >= 32
                && fragment.contains(where: \.isLetter)
                && fragment.contains(where: \.isNumber)
        }) {
            return true
        }
        let tokenParts = lowercased.split(separator: ".", omittingEmptySubsequences: false)
        return tokenParts.count == 3 && tokenParts.allSatisfy { part in
            part.count >= 8 && part.contains(where: \.isLetter) && part.contains(where: \.isNumber)
        }
    }
}

private enum ModelSettingsFileStoreError: LocalizedError {
    case invalidEndpoint
    case invalidModelIdentifier

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "服务地址无效；查询参数仅支持日期格式的 api-version，主机名或路径不得包含凭据或令牌。"
        case .invalidModelIdentifier:
            "模型标识格式无效；最多支持 128 个 ASCII 字符，且不得包含凭据或令牌形态。"
        }
    }
}

/// File-backed settings store. A corrupt or unreadable file never blocks the
/// app: it behaves as unconfigured and records the failure in
/// `lastPersistenceError` so the UI can surface the damage instead of hiding
/// it. The original file is left in place for recovery.
public final class ModelSettingsFileStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private var persistenceError: String?

    /// Set when the latest load, save, or clear failed; reset by a successful
    /// `clear()` or `save`. Reads are serialized with file operations.
    public var lastPersistenceError: String? {
        lock.lock()
        defer { lock.unlock() }
        return persistenceError
    }

    /// - Parameter directory: app-writable directory (Application Support on iOS).
    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("model-settings.json")
    }

    public func load() -> ModelServiceSettings? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            persistenceError = nil
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(ModelServiceSettings.self, from: data)
            guard let endpoint = ModelServiceEndpointValidator.validatedEndpointString(from: decoded.endpointURLString) else {
                throw ModelSettingsFileStoreError.invalidEndpoint
            }
            guard let modelIdentifier = ModelIdentifierValidator.validatedModelIdentifier(from: decoded.modelIdentifier) else {
                throw ModelSettingsFileStoreError.invalidModelIdentifier
            }
            let settings = ModelServiceSettings(
                endpointURLString: endpoint,
                modelIdentifier: modelIdentifier,
                includeScreenshot: decoded.includeScreenshot,
                serviceEndpointBinding: decoded.serviceEndpointBinding,
                serviceProtocol: decoded.serviceProtocol
            )
            persistenceError = nil
            return settings
        } catch {
            // A corrupt settings file must not block the app; report the
            // configured state as unset instead of guessing values.
            persistenceError = "设置文件无效或读取失败，已按未配置处理，原文件保留在原位置：\(error)"
            return nil
        }
    }

    public func save(_ settings: ModelServiceSettings) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard let endpoint = ModelServiceEndpointValidator.validatedEndpointString(from: settings.endpointURLString) else {
                throw ModelSettingsFileStoreError.invalidEndpoint
            }
            guard let modelIdentifier = ModelIdentifierValidator.validatedModelIdentifier(from: settings.modelIdentifier) else {
                throw ModelSettingsFileStoreError.invalidModelIdentifier
            }
            let validatedSettings = ModelServiceSettings(
                endpointURLString: endpoint,
                modelIdentifier: modelIdentifier,
                includeScreenshot: settings.includeScreenshot,
                serviceEndpointBinding: settings.serviceEndpointBinding,
                serviceProtocol: settings.serviceProtocol
            )
            let data = try JSONEncoder().encode(validatedSettings)
            try data.write(to: fileURL, options: .atomic)
            persistenceError = nil
        } catch {
            persistenceError = "设置文件保存失败：\(error.localizedDescription)"
            throw error
        }
    }

    @discardableResult
    public func clear() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            persistenceError = nil
            return true
        } catch {
            persistenceError = "设置文件清除失败，原文件保留在原位置：\(error)"
            return false
        }
    }
}

// MARK: - Sensitive content gate

/// Classifies observed screen content that must not reach a model request.
/// Element sensitivity reported by the adapter is authoritative; keyword rules
/// on identifiers, labels, and values are a supplementary guard, never an
/// authorization source.
public struct SensitiveContentClassifier: Sendable {
    public enum Kind: String, Equatable, Sendable {
        case password
        case verificationCode
        case credential
        case pairingSecret
    }

    public struct Finding: Equatable, Sendable {
        public let kind: Kind
        public let elementIdentifier: String

        public init(kind: Kind, elementIdentifier: String) {
            self.kind = kind
            self.elementIdentifier = elementIdentifier
        }
    }

    /// Matched case-insensitively against element identifiers and labels.
    private static let labelKeywords: [(Kind, [String])] = [
        (.password, ["password", "passwd", "passcode", "密码", "口令"]),
        (.verificationCode, ["verification code", "otp", "校验码", "短信码"]),
        (.credential, ["api key", "apikey", "token", "secret", "credential", "凭据", "密钥", "令牌", "访问密钥"]),
        (.pairingSecret, ["pairing", "配对"])
    ]

    /// Value patterns that indicate a secret even when the label looks harmless.
    private static let valuePatterns: [(Kind, [String])] = [
        (.credential, ["sk-", "xoxb-", "akia"])
    ]

    public init() {}

    public func findings(in elements: [ObservedElement]) -> [SensitiveContentClassifier.Finding] {
        var result: [SensitiveContentClassifier.Finding] = []
        for element in elements {
            var kinds: Set<Kind> = []
            if element.isSensitive {
                kinds.insert(.password)
            }
            let haystacks = [element.identifier, element.label, element.value]
                .compactMap { $0 }
                .map { $0.lowercased() }
            for (kind, keywords) in Self.labelKeywords {
                if haystacks.contains(where: { text in keywords.contains { text.contains($0) } }) {
                    kinds.insert(kind)
                }
            }
            if let value = element.value?.lowercased() {
                for (kind, patterns) in Self.valuePatterns {
                    if patterns.contains(where: { value.contains($0) }) {
                        kinds.insert(kind)
                    }
                }
            }
            for kind in kinds.sorted(by: { $0.rawValue < $1.rawValue }) {
                result.append(SensitiveContentClassifier.Finding(kind: kind, elementIdentifier: element.identifier))
            }
        }
        return result
    }
}

// MARK: - Request assembly

/// One observed element prepared for a model request. Sensitive elements are
/// dropped entirely; their values never enter the payload.
public struct ScreenElementText: Equatable, Sendable {
    public let identifier: String
    public let label: String?
    public let value: String?

    public init(identifier: String, label: String?, value: String?) {
        self.identifier = identifier
        self.label = label
        self.value = value
    }
}

/// The exact content a model request carries. Screen text is limited to the
/// elements needed for the current planning step; the screenshot is included
/// only when the user opted in and no sensitive elements were detected.
public struct ModelTaskRequestPayload: Equatable, Sendable {
    public let modelIdentifier: String
    public let taskDescription: String
    public let screenElements: [ScreenElementText]
    public let screenshotPNGData: Data?

    public init(
        modelIdentifier: String,
        taskDescription: String,
        screenElements: [ScreenElementText],
        screenshotPNGData: Data?
    ) {
        self.modelIdentifier = modelIdentifier
        self.taskDescription = taskDescription
        self.screenElements = screenElements
        self.screenshotPNGData = screenshotPNGData
    }
}

public enum RequestAssemblyOutcome: Equatable, Sendable {
    case ready(ModelTaskRequestPayload)
    case invalidModelIdentifier
    /// Sensitive content could not be excluded; upload is paused until the user
    /// explicitly confirms the necessary data transfer on the phone.
    case blocked(findings: [SensitiveContentClassifier.Finding])
}

/// Single implementation of the observation-to-payload conversion, including
/// the sensitive-content gate (§6.3, §8.2).
public struct ModelRequestBuilder: Sendable {
    private let classifier: SensitiveContentClassifier

    public init(classifier: SensitiveContentClassifier = SensitiveContentClassifier()) {
        self.classifier = classifier
    }

    /// - Parameters:
    ///   - includeScreenshot: the user's image-upload preference. The screenshot
    ///     is dropped when this is false or any sensitive element was detected.
    ///   - userConfirmedSensitiveUpload: set only after the user explicitly
    ///     confirmed this transfer; otherwise sensitive findings block assembly.
    public func assemble(
        taskDescription: String,
        observation: DeviceObservation,
        modelIdentifier: String,
        includeScreenshot: Bool,
        userConfirmedSensitiveUpload: Bool
    ) -> RequestAssemblyOutcome {
        guard let validatedModelIdentifier = ModelIdentifierValidator.validatedModelIdentifier(from: modelIdentifier) else {
            return .invalidModelIdentifier
        }
        let findings = classifier.findings(in: observation.elements)
        if !findings.isEmpty && !userConfirmedSensitiveUpload {
            return .blocked(findings: findings)
        }
        let sensitiveIDs = Set(findings.map { $0.elementIdentifier })
        let screenElements = observation.elements
            .filter { !sensitiveIDs.contains($0.identifier) }
            .map { ScreenElementText(identifier: $0.identifier, label: $0.label, value: $0.value) }
        return .ready(ModelTaskRequestPayload(
            modelIdentifier: validatedModelIdentifier,
            taskDescription: taskDescription,
            screenElements: screenElements,
            screenshotPNGData: includeScreenshot && findings.isEmpty ? observation.screenshotData : nil
        ))
    }
}

// MARK: - Plan parsing

/// One structured planning step returned by the model. The model's text can
/// never grant authorization; it only proposes the next action and an
/// independently checkable expectation.
public struct ModelPlanStep: Equatable, Sendable {
    public let thought: String?
    public let action: Action?
    public let expectation: GoalExpectation?
    public let taskComplete: Bool
    public let summary: String?

    public init(
        thought: String?,
        action: Action?,
        expectation: GoalExpectation?,
        taskComplete: Bool,
        summary: String?
    ) {
        self.thought = thought
        self.action = action
        self.expectation = expectation
        self.taskComplete = taskComplete
        self.summary = summary
    }
}

public enum ModelPlanParserError: Error, Equatable, Sendable {
    case invalidJSON(String)
    case invalidAction(String)
    case invalidExpectation(String)
}

/// Single implementation of model-response parsing. Unknown shapes are errors;
/// they are never guessed into actions.
public struct ModelPlanParser: Sendable {
    public init() {}

    public func parse(_ data: Data) throws -> ModelPlanStep {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ModelPlanParserError.invalidJSON("Response is not valid JSON.")
        }
        guard let root = json as? [String: Any] else {
            throw ModelPlanParserError.invalidJSON("Top-level JSON value is not an object.")
        }

        let taskComplete = (root["taskComplete"] as? Bool) ?? false
        let thought = root["thought"] as? String
        let summary = root["summary"] as? String
        let action = try parseAction(root["action"])
        let expectation = try parseExpectation(root["expectation"])
        if action == nil && !taskComplete {
            throw ModelPlanParserError.invalidAction("A non-final step must propose exactly one action.")
        }
        return ModelPlanStep(
            thought: thought,
            action: action,
            expectation: expectation,
            taskComplete: taskComplete,
            summary: summary
        )
    }

    private func parseAction(_ value: Any?) throws -> Action? {
        guard let raw = value as? [String: Any] else {
            if value == nil { return nil }
            throw ModelPlanParserError.invalidAction("Action must be an object.")
        }
        guard let kind = raw["kind"] as? String else {
            throw ModelPlanParserError.invalidAction("Action is missing 'kind'.")
        }
        switch kind {
        case "openApp":
            guard let bundleID = raw["bundleID"] as? String else {
                throw ModelPlanParserError.invalidAction("openApp requires bundleID.")
            }
            return Action(kind: .openApp(bundleID: bundleID))
        case "tap":
            guard let elementID = raw["elementID"] as? String else {
                throw ModelPlanParserError.invalidAction("tap requires elementID.")
            }
            return Action(kind: .tap(elementID: elementID))
        case "tapText":
            guard let text = raw["text"] as? String else {
                throw ModelPlanParserError.invalidAction("tapText requires text.")
            }
            return Action(kind: .tapText(text: text, exact: raw["exact"] as? Bool ?? false))
        case "goBack":
            return Action(kind: .goBack)
        case "tapCoordinate":
            guard let x = raw["x"] as? Double, let y = raw["y"] as? Double else {
                throw ModelPlanParserError.invalidAction("tapCoordinate requires numeric x and y.")
            }
            return Action(kind: .tapCoordinate(x: x, y: y))
        case "enterText":
            guard let elementID = raw["elementID"] as? String, let text = raw["text"] as? String else {
                throw ModelPlanParserError.invalidAction("enterText requires elementID and text.")
            }
            return Action(kind: .enterText(elementID: elementID, text: text))
        case "pressKey":
            guard let key = raw["key"] as? String else {
                throw ModelPlanParserError.invalidAction("pressKey requires key.")
            }
            return Action(kind: .pressKey(key))
        case "scroll":
            guard let directionRaw = raw["direction"] as? String,
                  let direction = ScrollDirection(rawValue: directionRaw) else {
                throw ModelPlanParserError.invalidAction("scroll requires a valid direction.")
            }
            let amount = (raw["amount"] as? Double) ?? 0.5
            return Action(kind: .scroll(direction: direction, amount: amount))
        case "swipe":
            guard
                let from = parseFrame(raw["from"]),
                let to = parseFrame(raw["to"])
            else {
                throw ModelPlanParserError.invalidAction("swipe requires from and to frames.")
            }
            return Action(kind: .swipe(from: from, to: to))
        default:
            throw ModelPlanParserError.invalidAction("Unknown action kind '\(kind)'.")
        }
    }

    private func parseExpectation(_ value: Any?) throws -> GoalExpectation? {
        guard let raw = value as? [String: Any] else {
            if value == nil { return nil }
            throw ModelPlanParserError.invalidExpectation("Expectation must be an object.")
        }
        guard let description = raw["description"] as? String else {
            throw ModelPlanParserError.invalidExpectation("Expectation requires description.")
        }
        guard let condition = raw["condition"] as? [String: Any],
              let type = condition["type"] as? String else {
            throw ModelPlanParserError.invalidExpectation("Expectation requires a condition with a type.")
        }
        switch type {
        case "foregroundAppIs":
            guard let appID = condition["appID"] as? String else {
                throw ModelPlanParserError.invalidExpectation("foregroundAppIs requires appID.")
            }
            return GoalExpectation(description: description, condition: .foregroundAppIs(appID))
        case "elementIsVisible":
            guard let appID = condition["appID"] as? String,
                  let elementID = condition["elementID"] as? String else {
                throw ModelPlanParserError.invalidExpectation("elementIsVisible requires appID and elementID.")
            }
            return GoalExpectation(description: description, condition: .elementIsVisible(appID: appID, elementID: elementID))
        case "elementValueEquals":
            guard let appID = condition["appID"] as? String,
                  let elementID = condition["elementID"] as? String,
                  let expectedValue = condition["expectedValue"] as? String else {
                throw ModelPlanParserError.invalidExpectation("elementValueEquals requires appID, elementID and expectedValue.")
            }
            return GoalExpectation(description: description, condition: .elementValueEquals(appID: appID, elementID: elementID, expectedValue: expectedValue))
        case "elementSignatureGained":
            guard let appID = condition["appID"] as? String,
                  let signature = condition["signature"] as? String else {
                throw ModelPlanParserError.invalidExpectation("elementSignatureGained requires appID and signature.")
            }
            return GoalExpectation(description: description, condition: .elementSignatureGained(appID: appID, signature: signature))
        default:
            throw ModelPlanParserError.invalidExpectation("Unknown condition type '\(type)'.")
        }
    }

    private func parseFrame(_ value: Any?) -> ElementFrame? {
        guard let raw = value as? [String: Any],
              let x = raw["x"] as? Double,
              let y = raw["y"] as? Double,
              let width = raw["width"] as? Double,
              let height = raw["height"] as? Double else {
            return nil
        }
        return ElementFrame(x: x, y: y, width: width, height: height)
    }
}
