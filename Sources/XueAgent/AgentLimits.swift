import Foundation

/// Per-run limits are independent of the transcript's retention policy.
/// The standard budget fits a real navigation task (openApp → several taps
/// with recovery re-observations → verify): the former 12-tool ceiling
/// aborted mid-task on multi-step goals without any misbehavior.
public struct AgentLimits: Equatable, Sendable {
    public var maxModelCalls: Int
    public var maxToolCalls: Int
    public var maxDuration: TimeInterval
    public var contextWindow: Int
    public var outputReserve: Int
    /// A run that produces no model events, tool activity, or stream bytes
    /// for longer than this is wedged: the watchdog aborts it instead of
    /// leaving the conversation running forever.
    public var stallTimeout: TimeInterval

    public init(
        maxModelCalls: Int = 60,
        maxToolCalls: Int = 40,
        maxDuration: TimeInterval = 1_200,
        contextWindow: Int = 131_072,
        outputReserve: Int = 8_192,
        stallTimeout: TimeInterval = 120
    ) {
        self.maxModelCalls = max(1, maxModelCalls)
        self.maxToolCalls = max(1, maxToolCalls)
        self.maxDuration = max(1, maxDuration)
        self.contextWindow = max(4_096, contextWindow)
        self.outputReserve = min(max(1_024, outputReserve), self.contextWindow / 2)
        self.stallTimeout = max(1, stallTimeout)
    }

    public static let standard = AgentLimits()
    public static let maxMessageCharacters = 4_000
}
