import ActivityKit
import Foundation

struct TaskProgressAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        var phase: String
        var completedSteps: Int
        var isRunning: Bool
        var needsAttention: Bool
    }
    var conversationID: UUID

    var conversationURL: URL {
        URL(string: "xue://conversation/\(conversationID.uuidString)")!
    }
}
