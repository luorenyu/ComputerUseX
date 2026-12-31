import Foundation

public enum ControlOwnership: String, Codable, Sendable {
    case agent
    case user
    case safetyIntervention
}

/// Small, thread-safe arbitration primitive for streaming actions. A user
/// input invalidates the current agent generation so in-flight actions can
/// stop without stealing control back from the user.
public final class UserInputArbitrator: @unchecked Sendable {
    public static let shared = UserInputArbitrator()
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var owner: ControlOwnership = .agent

    private init() {}

    public func beginAgentAction() -> UInt64 {
        lock.withLock { owner = .agent; return generation }
    }

    @discardableResult
    public func registerUserInput() -> UInt64 {
        lock.withLock { generation &+= 1; owner = .user; return generation }
    }

    public func interveneForSafety() { lock.withLock { generation &+= 1; owner = .safetyIntervention } }

    public func canContinue(agentGeneration: UInt64) -> Bool {
        lock.withLock { generation == agentGeneration && owner == .agent }
    }

    public var currentGeneration: UInt64 { lock.withLock { generation } }
    public var currentOwner: ControlOwnership { lock.withLock { owner } }
}
