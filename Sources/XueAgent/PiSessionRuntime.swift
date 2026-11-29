import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueCore

/// Error surfaced by the session runtime glue itself (distinct from Pi's
/// AgentSessionError so host diagnostics can tell adapter gaps from Pi paths).
public enum PiSessionError: Error, LocalizedError {
    /// No run has bound a transport resolution yet, so compaction cannot
    /// reach a model. Cancelling compaction is always the safe outcome.
    case missingTransportResolution

    public var errorDescription: String? {
        switch self {
        case .missingTransportResolution: "上下文压缩缺少可用的模型传输，已取消本次压缩。"
        }
    }
}

/// Per-run resolution handed to the privacy compaction hook: the model the
/// run uses, the placeholder auth that satisfies Pi's request gate, and the
/// bound streamFn that holds the only real credential path.
public struct SessionPrivacyResolution: Sendable {
    public let model: Model
    public let apiKey: String
    public let headers: ProviderHeaders?
    public let env: [String: String]?
    public let streamFn: StreamFn?
    public let sessionId: String?

    public init(
        model: Model, apiKey: String, headers: ProviderHeaders? = nil,
        env: [String: String]? = nil, streamFn: StreamFn?, sessionId: String? = nil
    ) {
        self.model = model
        self.apiKey = apiKey
        self.headers = headers
        self.env = env
        self.streamFn = streamFn
        self.sessionId = sessionId
    }
}

/// Connects the session_before_compact hook to the currently bound run
/// transport. The session is built before a run binds its model service, so
/// the hook resolves lazily through this bridge; the controller re-binds it
/// on every run.
public final class PrivacyCompactionBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var provider: (@Sendable () async throws -> SessionPrivacyResolution)?

    public init() {}

    public func update(provider: (@Sendable () async throws -> SessionPrivacyResolution)?) {
        lock.lock()
        self.provider = provider
        lock.unlock()
    }

    func resolve() async throws -> SessionPrivacyResolution {
        guard let current = currentProvider() else { throw PiSessionError.missingTransportResolution }
        return try await current()
    }

    private func currentProvider() -> (@Sendable () async throws -> SessionPrivacyResolution)? {
        lock.lock()
        defer { lock.unlock() }
        return provider
    }
}

/// The privacy boundary for Pi-owned compaction. Pi picks the cut points and
/// prepares the summary inputs; this hook filters those inputs 1:1 with the
/// same rules as the persisted transcript, runs the official compact, and
/// hands its result back. It must never throw: HookRunner swallows handler
/// errors and would then fall back to an unfiltered summary, so every failure
/// — filtering, transport, summary — cancels the compaction instead.
public enum PiSessionPrivacyHook {
    public static func loadedHook(
        bridge: PrivacyCompactionBridge,
        settingsManager: SettingsManager,
        onCompactionFailure: (@Sendable () async -> Void)? = nil,
        onInputBoundary: (@Sendable (_ settling: Bool) async -> Void)? = nil
    ) -> LoadedHook {
        let handler: HookHandler = { event, _ in
            guard let compaction = event as? SessionBeforeCompactEvent else { return nil }
            do {
                let resolution = try await bridge.resolve()
                // A nil streamFn makes Pi fall back to its default HTTP client,
                // bypassing host endpoint and credential binding. Fail closed.
                guard let streamFn = resolution.streamFn else {
                    throw PiSessionError.missingTransportResolution
                }
                var preparation = compaction.preparation
                // No raw device parameters, results or images reach the
                // summarizer, so its output cannot reintroduce those payloads
                // into the stored summary. Pi's cut points are kept as-is.
                preparation.messagesToSummarize = try ConversationMessageSafety.forSummary(preparation.messagesToSummarize)
                preparation.turnPrefixMessages = try ConversationMessageSafety.forSummary(preparation.turnPrefixMessages)
                // Pi extracts file paths before this hook. The device host has
                // no file tools; do not append any unfiltered path metadata.
                preparation.fileOps = createFileOps()
                let privacyInstructions = """
                不要推测、重构或补全已省略、遮盖或过滤的敏感信息、设备参数、工具原始结果或图片内容。
                历史观察、旧工具结果和摘要只用于背景，不代表当前设备状态，也不构成用户对新操作的授权；需要时重新观察并获取本轮授权。
                """
                let instructions = [compaction.customInstructions, privacyInstructions]
                    .compactMap { $0 }.joined(separator: "\n\n")
                // Mirror AgentSession's own summary retry policy so hook-driven
                // compaction retries exactly as the built-in path would.
                let retry = settingsManager.getRetrySettings()
                let result = try await PiSwiftCodingAgent.compact(
                    preparation,
                    resolution.model,
                    resolution.apiKey,
                    headers: resolution.headers,
                    env: resolution.env,
                    customInstructions: instructions,
                    signal: compaction.signal,
                    streamFn: streamFn,
                    retry: RetryPolicy(
                        enabled: retry.enabled ?? true,
                        maxRetries: retry.maxRetries ?? 2,
                        baseDelayMs: Double(retry.baseDelayMs ?? 1_000),
                        maxAgentDelayMs: Double(retry.maxAgentDelayMs ?? 10_000)
                    ),
                    sessionId: resolution.sessionId
                )
                return SessionBeforeCompactResult(cancel: false, compaction: result)
            } catch is CancellationError {
                DeviceToolDiagnostics.record("compaction=privacyFilteredCancelled reason=cancelled")
                return SessionBeforeCompactResult(cancel: true)
            } catch {
                let hostTaskCancelled = Task.isCancelled
                let intentionallyCancelled = compaction.signal?.isCancelled == true || hostTaskCancelled
                DeviceToolDiagnostics.record("compaction=privacyFilteredCancelled reason=\(intentionallyCancelled ? "cancelled" : "filterOrSummaryFailed")")
                // Only a real failure records contextBudget. A stop can cancel
                // the signal while a provider surfaces an unrelated error.
                // This callback must not await session.abort(), which would
                // wait on the very compaction hook currently executing.
                if !intentionallyCancelled { await onCompactionFailure?() }
                return SessionBeforeCompactResult(cancel: true)
            }
        }
        let cancelTree: HookHandler = { _, _ in
            // Branch navigation has no host UI or filtered summary path yet.
            // Cancel before Pi can summarize raw branch entries directly.
            SessionBeforeTreeResult(cancel: true)
        }
        let turnEnd: HookHandler = { _, _ in
            await onInputBoundary?(false)
            return nil
        }
        let beforeSettle: HookHandler = { _, _ in
            await onInputBoundary?(true)
            return nil
        }
        return LoadedHook(
            path: "xue://privacy-compaction",
            resolvedPath: "xue://privacy-compaction",
            handlers: [
                "session_before_compact": [handler], "session_before_tree": [cancelTree],
                "turn_end": [turnEnd], "agent_before_settle": [beforeSettle]
            ]
        )
    }
}

/// Embedded sessions receive resources only from the host. Implementing an
/// empty loader avoids even discovering machine-local skills, instructions,
/// extensions, prompts, or tools at initialization and reload.
private struct EmptyPiSessionResourceLoader: ResourceLoader {
    func areExtensionsDisabled() -> Bool { true }
    func getExtensions() -> ExtensionsResult { ExtensionsResult(paths: [], diagnostics: []) }
    func getSkills() -> (skills: [Skill], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getPrompts() -> (prompts: [PromptTemplate], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getThemes() -> (themes: [HookThemeInfo], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getAgentsFiles() -> [ContextFile] { [] }
    func getSystemPrompt() -> String? { nil }
    func getSystemPromptSource() -> SystemPromptSource? { nil }
    func getAppendSystemPrompt() -> [String] { [] }
    func getAppendSystemPromptSources() -> [SystemPromptSource] { [] }
    func getPathMetadata() -> [String: PathMetadata] { [:] }
    func extendResources(_ paths: ResourceExtensionPaths) {}
    func reload() async {}
}

/// The in-memory stack behind one AgentSession: Pi owns the message tree,
/// compaction and retry; xue keeps credentials, privacy filtering and device
/// tools at the edges.
public struct PiSessionComponents {
    public let authStorage: AuthStorage
    public let modelRegistry: ModelRegistry
    public let settingsManager: SettingsManager
    public let sessionManager: SessionManager
    public let privacyBridge: PrivacyCompactionBridge
    public let hookRunner: HookRunner
}

public enum PiSessionFactory {
    /// Placeholder handed to Pi wherever it wants an api key. The real key is
    /// only ever read inside the bound transport (streamFn), never stored in
    /// the registry or session tree.
    public static let placeholderAPIKey = "xue-keychain-managed"

    /// Construct every embedded agent with Pi's native coding-message converter.
    /// The pinned Agent keeps its converter private after initialization, so this
    /// contract must be installed through AgentOptions before creating a session.
    /// ID projection is bound to the initial model: create a new agent when
    /// changing models, as the host does for every run. Pi's mutable model setter
    /// cannot update its private converter after construction.
    public static func makeAgent(_ options: AgentOptions = AgentOptions()) -> Agent {
        var options = options
        let model = options.initialState?.model ?? AgentState().model
        options.convertToLlm = { PiToolCallIDs.normalized(PiSwiftCodingAgent.convertToLlm($0), model: model) }
        return Agent(options)
    }

    /// Builds a complete session around an agent created by makeAgent(_:).
    /// `directory` only anchors cwd; auth, settings, registry and session are
    /// always memory-only. `entries` seeds the authoritative Pi tree from a
    /// restored archive so compaction history survives app restarts.
    public static func makeSession(
        agent: Agent,
        directory: URL? = nil,
        entries: [FileEntry]? = nil,
        settings: Settings? = nil,
        privacyBridge: PrivacyCompactionBridge? = nil,
        limits: AgentLimits = .standard,
        onCompactionFailure: (@Sendable () async -> Void)? = nil,
        onInputBoundary: (@Sendable (_ settling: Bool) async -> Void)? = nil
    ) throws -> (session: AgentSession, components: PiSessionComponents) {
        let cwd = directory?.path ?? FileManager.default.currentDirectoryPath
        let authStorage = AuthStorage(storage: InMemoryAuthStorageBackend())
        let modelRegistry = ModelRegistry(
            authStorage, directory?.path,
            modelsStore: InMemoryCodingAgentModelsStore(),
            networkEnabled: false
        )
        let settingsManager = SettingsManager.inMemory(sessionSettings(settings, limits: limits))
        let sessionManager = SessionManager.inMemory(cwd, entries: entries)
        let bridge = privacyBridge ?? PrivacyCompactionBridge()
        let hookRunner = HookRunner(
            [PiSessionPrivacyHook.loadedHook(
                bridge: bridge, settingsManager: settingsManager,
                onCompactionFailure: onCompactionFailure,
                onInputBoundary: onInputBoundary
            )],
            cwd, sessionManager, modelRegistry, settingsManager: settingsManager
        )
        // The host owns the persona: force the agent's system prompt verbatim
        // instead of Pi's coding-agent sections (preamble/tools/docs).
        var promptOptions = BuildSystemPromptOptions(cwd: cwd)
        promptOptions.forceSystemPrompt = agent.state.systemPrompt
        let tools = agent.state.tools
        let toolNames = tools.map(\.name)
        let config = AgentSessionConfig(
            agent: agent,
            sessionManager: sessionManager,
            settingsManager: settingsManager,
            resourceLoader: EmptyPiSessionResourceLoader(),
            systemPromptOptions: promptOptions,
            hookRunner: hookRunner,
            modelRegistry: modelRegistry,
            usesDefaultTools: false,
            allowedToolNames: Set(toolNames),
            toolRegistry: Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { _, newer in newer }),
            toolRegistryOrder: toolNames
        )
        let session = AgentSession(config: config)
        return (session, PiSessionComponents(
            authStorage: authStorage,
            modelRegistry: modelRegistry,
            settingsManager: settingsManager,
            sessionManager: sessionManager,
            privacyBridge: bridge,
            hookRunner: hookRunner
        ))
    }

    private static func sessionSettings(_ supplied: Settings?, limits: AgentLimits) -> Settings {
        var settings = supplied ?? Settings()
        let retry = settings.retry
        settings.retry = RetrySettings(
            enabled: retry?.enabled ?? true,
            maxRetries: retry?.maxRetries ?? 2,
            baseDelayMs: retry?.baseDelayMs ?? 1_000,
            maxAgentDelayMs: retry?.maxAgentDelayMs ?? 10_000,
            provider: ProviderRetrySettings(timeoutMs: 60_000, maxRetries: 0, maxRetryDelayMs: 0)
        )

        // Keep Pi's normal 16K reserve / 20K history for standard windows.
        // The compaction threshold must also cover the host's output reserve:
        // otherwise the host rejects requests before Pi considers compacting.
        let window = max(1, limits.contextWindow)
        let reserveCap = max(0, window - 1)
        let outputReserve = min(max(0, limits.outputReserve), reserveCap)
        func adjusted(_ reserve: Int?, _ recent: Int?) -> (reserve: Int, recent: Int) {
            let preferred = min(max(0, reserve ?? DEFAULT_COMPACTION_SETTINGS.reserveTokens), window / 4)
            let reserve = min(max(outputReserve, preferred), reserveCap)
            let available = window - reserve
            let recentCap = min(available - 1, available / 2)
            return (reserve, min(max(0, recent ?? DEFAULT_COMPACTION_SETTINGS.keepRecentTokens), recentCap))
        }
        var compaction = settings.compaction ?? CompactionSettingsOverrides()
        let base = adjusted(compaction.reserveTokens, compaction.keepRecentTokens)
        compaction.reserveTokens = base.reserve
        compaction.keepRecentTokens = base.recent
        compaction.modelOverrides = compaction.modelOverrides?.mapValues { override in
            let value = adjusted(override.reserveTokens ?? base.reserve, override.keepRecentTokens ?? base.recent)
            return CompactionModelOverride(reserveTokens: value.reserve, keepRecentTokens: value.recent)
        }
        settings.compaction = compaction
        return settings
    }

    /// Binds a run's transport resolution: registers the placeholder auth for
    /// the model's provider (so Pi's request gate and built-in compaction path
    /// can resolve a request) and hands the hook the bound streamFn carrying
    /// the real credential path. Called once per run by the controller.
    public static func bind(
        _ components: PiSessionComponents,
        model: Model,
        streamFn: StreamFn?,
        sessionId: String? = nil
    ) {
        components.authStorage.setRuntimeApiKey(model.provider, placeholderAPIKey)
        components.privacyBridge.update(provider: {
            SessionPrivacyResolution(
                model: model, apiKey: placeholderAPIKey,
                streamFn: streamFn, sessionId: sessionId
            )
        })
    }
}

/// Compatibility entry points for native Pi archives. The shared archive
/// implementation owns active-branch capture, privacy filtering and strict
/// validation; this helper only handles standalone atomic file storage.
public enum PiSessionJournal {
    /// Export the active native branch and write it atomically. Filtration
    /// failures throw: silently keeping a payload is never acceptable.
    public static func save(_ sessionManager: SessionManager, to url: URL) throws {
        let safe = try PiConversationArchive.snapshot(manager: sessionManager)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(safe.utf8)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    public static func filtered(_ jsonl: String) throws -> String {
        try PiConversationArchive.filtered(jsonl)
    }

    /// Parses a journal file back into Pi entries for session restore.
    public static func restoreEntries(from url: URL) throws -> [FileEntry] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return try PiConversationArchive.validatedEntries(content)
    }
}
