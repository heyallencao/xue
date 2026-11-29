import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent
import XueCore

@MainActor
func runHistoryRecoveryChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("xue-history-recovery-checks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    for (name, source) in [
        ("corrupt", "{broken json"),
        ("retired-schema", "{\"schemaVersion\":1,\"conversations\":[],\"preserve\":true}"),
        ("unsupported", "{\"schemaVersion\":999,\"conversations\":[],\"preserve\":true}"),
        ("invalid-version", "{\"schemaVersion\":true,\"conversations\":[]}")
    ] {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("conversations.json")
        let original = Data(source.utf8)
        try original.write(to: file)
        let store = ConversationStore(directory: directory)
        let transport = HistoryRecoveryNoNetwork()
        let controller = AgentConversationController(store: store, credentialProvider: transport, transport: transport)

        await controller.restoreLatest()
        try HistoryRecoveryRequire(controller.sessions.isEmpty && controller.historyRequiresExplicitClear,
                    "Unreadable history must expose recovery even when there are no visible sessions (\(name)).")
        try HistoryRecoveryRequire(controller.statusMessage != nil, "Recovery must explain why history cannot be loaded.")
        try HistoryRecoveryRequire(try Data(contentsOf: file) == original, "Loading protected history changed its bytes.")
        let configuration = ModelServiceConfiguration(endpointURL: URL(string: "https://recovery.invalid/v1/chat/completions")!, modelIdentifier: "recovery-check")
        try HistoryRecoveryRequire(!controller.submit("keep this draft", configuration: configuration),
                                   "A protected store must refuse submission so the composer can keep its draft.")
        try HistoryRecoveryRequire(!controller.isRunning, "Rejected protected-history submission started a run.")
        let initialID = controller.conversation.id
        await controller.newConversation()
        try HistoryRecoveryRequire(controller.conversation.id != initialID && controller.historyRequiresExplicitClear,
                    "New conversation must not dismiss the explicit recovery requirement.")
        await controller.openConversation(id: UUID())
        try HistoryRecoveryRequire(controller.historyRequiresExplicitClear, "Opening a missing conversation dismissed recovery.")

        do {
            try await store.save(AgentConversation())
            throw CheckFailure(message: "Save overwrote protected history.")
        } catch ConversationStoreError.historyRequiresExplicitClear { }
        do {
            try await store.delete(id: UUID())
            throw CheckFailure(message: "Single deletion bypassed explicit recovery.")
        } catch ConversationStoreError.historyRequiresExplicitClear { }
        try HistoryRecoveryRequire(await store.requiresExplicitClear, "A failed mutation cleared the recovery flag.")
        try HistoryRecoveryRequire(try Data(contentsOf: file) == original, "A blocked mutation changed original bytes.")

        // Force an atomic-write failure without depending on permissions (which
        // differ under CI/root). Preserve the original fixture beside the obstruction.
        let backup = directory.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await controller.deleteAllConversations()
        try HistoryRecoveryRequire(controller.historyRequiresExplicitClear && controller.sessions.isEmpty,
                    "Failed explicit clear must leave recovery available for retry.")
        try HistoryRecoveryRequire(await store.requiresExplicitClear, "Failed explicit clear unprotected the store.")
        try HistoryRecoveryRequire(try Data(contentsOf: backup) == original, "Failed clear changed the protected original.")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)

        await controller.deleteAllConversations()
        try HistoryRecoveryRequire(!controller.historyRequiresExplicitClear && controller.sessions.isEmpty,
                    "Successful explicit clear must update the UI recovery state.")
        try HistoryRecoveryRequire(!(await store.requiresExplicitClear), "Successful clear did not unblock the store.")
        try HistoryRecoveryRequire(await store.persistenceError == nil, "Successful clear left a persistence error.")
        let emptyReload = ConversationStore(directory: directory)
        try HistoryRecoveryRequire(!(await emptyReload.requiresExplicitClear), "Cleared index is unreadable on cold restart.")
        try HistoryRecoveryRequire(await emptyReload.all().isEmpty, "Cleared index contains old sessions.")

        let fresh = try nativeConversationFixture(messages: [.user(UserMessage(content: .text("after explicit recovery")))])
        try await store.save(fresh)
        let reopened = ConversationStore(directory: directory)
        try HistoryRecoveryRequire(await reopened.load(id: fresh.id) != nil, "Persistence did not recover after explicit clear.")
        try HistoryRecoveryRequire(await transport.calls == 0, "Local history recovery unexpectedly contacted a model service.")
    }

    let missing = ConversationStore(directory: root.appendingPathComponent("missing"))
    try HistoryRecoveryRequire(!(await missing.requiresExplicitClear), "Missing history must be a normal empty store.")
    let memory = ConversationStore()
    try HistoryRecoveryRequire(!(await memory.requiresExplicitClear), "An in-memory store unexpectedly requires recovery.")

    // A transient write failure can be retried; it must not be presented as
    // unreadable history that requires destructive recovery.
    let directory = root.appendingPathComponent("transient")
    let store = ConversationStore(directory: directory)
    let saved = AgentConversation()
    try await store.save(saved)
    let file = directory.appendingPathComponent("conversations.json")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    do {
        try await store.save(AgentConversation())
        throw CheckFailure(message: "Obstructed write unexpectedly succeeded.")
    } catch ConversationStoreError.persistenceFailed { }
    try HistoryRecoveryRequire(!(await store.requiresExplicitClear), "Transient write failure incorrectly requires destructive recovery.")
    try HistoryRecoveryRequire(await store.load(id: saved.id) != nil, "Transient failure lost the saved in-memory conversation.")
    try FileManager.default.removeItem(at: file)
    try await store.save(saved)
    try HistoryRecoveryRequire(await store.persistenceError == nil, "Successful write retry did not clear the error.")
    print("History recovery checks passed (native-only schema, protected history, explicit clear failure/retry and no network).")
}

private func HistoryRecoveryRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message: message) }
}

private actor HistoryRecoveryNoNetwork: ModelCredentialProvider, ModelHTTPTransport {
    private(set) var calls = 0

    func currentCredential(for endpointURL: URL) async -> String? {
        calls += 1
        return nil
    }

    func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        calls += 1
        throw ModelHTTPTransportError.invalidResponse
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        calls += 1
        throw ModelHTTPTransportError.invalidResponse
    }
}
