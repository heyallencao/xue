import Foundation
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent

/// Seed tests through the same native tree used by production, rather than
/// keeping a second message-envelope writer for fixtures.
func nativeConversationFixture(
    id: UUID = UUID(), createdAt: Date = Date(), updatedAt: Date = Date(),
    status: AgentConversation.Status = .ready, messages: [AgentMessage] = []
) throws -> AgentConversation {
    let manager = SessionManager.inMemory()
    for message in messages { _ = manager.appendMessage(message) }
    var conversation = AgentConversation(id: id, createdAt: createdAt, updatedAt: updatedAt, status: status)
    try PiConversationArchive.capture(manager, into: &conversation)
    return conversation
}

func appendNativeConversationFixture(_ message: AgentMessage, to conversation: inout AgentConversation) throws {
    let manager = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: conversation))
    _ = manager.appendMessage(message)
    try PiConversationArchive.capture(manager, into: &conversation)
}
