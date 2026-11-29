import Foundation
import XueAgent

@main
struct XueAgentChecks {
    static func main() async throws {
        let limits = AgentLimits.standard
        // The standard budget must cover a real navigation task (openApp →
        // several taps with recovery re-observations → verify) while staying
        // bounded. Update these pins deliberately with any limit change.
        guard limits.contextWindow > limits.outputReserve,
              limits.maxModelCalls == 60,
              limits.maxToolCalls == 40,
              limits.maxDuration == 1_200 else {
            throw CheckFailure(message: "Agent limits must preserve the standard task budgets.")
        }
        print("Agent budget check passed.")
        try await runTransportChecks()
        try await runConversationChecks()
        try await runHistoryRecoveryChecks()
        try await runDeviceAgentChecks()
        try await runDeviceOwnershipChecks()
        try await runPiSessionChecks()
        try await runPiToolCallIDChecks()
        try await runPiConversationArchiveChecks()
        try await runPiModelBoundaryChecks()
        try await runAgentRuntimeChecks()
        try await runModelServiceProtocolChecks()
    }
}

struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw CheckFailure(message: message) }
}
